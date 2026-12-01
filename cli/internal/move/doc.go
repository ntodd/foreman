// Package move is the data plane for moving an environment's VM from one
// box to another. The box agent runs it as a child process: `foreman-move
// serve` once per box to receive moves, and `foreman-move send` once per
// move on the box the VM is leaving.
//
// # Process interface
//
// Configuration and commands arrive on stdin as one JSON object per line,
// never in argv (argv shows up in ps). Events go to stdout as one JSON
// object per line. Stderr is free-form diagnostics.
//
// serve reads {"listen": "host:port"} first, listens there and emits
// {"event":"listening","address":"<actual address>"}. Further lines are
// one of
//
//	{"expect": {"move_id", "token", "dir", "files": [{"name", "base"?}], "mode", "live"?: {"migrate_socket"}}}
//	{"cancel": "<move_id>"}
//	{"verdict": {"move_id", "ok", "reason"?}}
//
// and it emits, per move, "progress" (move_id, phase, bytes; at most every
// 500 ms), "config" (move_id, json: the VM config Cloud Hypervisor sent;
// live only), "handover" (live only), and then exactly one of "received"
// or "failed" (move_id, reason; plus handover in live mode). A command it
// can't act on gets {"event":"error","move_id"?,"reason"}, except an
// expectation that doesn't validate, which gets "failed" because that
// move can't happen (unless its move_id is already expected: failing it
// would read as the existing move failing). Cancelling a move emits
// "failed" with reason "cancelled". serve shuts down when stdin closes,
// failing any move in progress.
//
// send reads one line:
//
//	{"connect", "move_id", "token", "dir", "files", "mode", "live"?: {"api_socket", "migrate_socket", "downtime_ms"}}
//
// and emits "progress", "handover" (live), and finally "sent" or "failed"
// (reason, handover), exiting 0 only after "sent". A later {"cancel":true}
// line, or stdin closing, aborts the move.
//
// # Wire protocol, version 1
//
// One TCP connection per move, sender to receiver. Tailscale (WireGuard)
// already encrypts and authenticates the boxes; the protocol only proves
// that both ends know the move's token, because other things on the
// tailnet can reach the port.
//
// Every message is a frame: a 1-byte type, a 4-byte big-endian payload
// length and the payload. Frames over 8 MiB are refused, and before the
// handshake has finished anything over 4 KiB is.
//
//	type  name          from      payload
//	0x01  HELLO         sender    JSON {"version":1,"move_id":"…","nonce":"<base64, 32 bytes>"}
//	0x02  CHALLENGE     receiver  server nonce, 32 bytes
//	0x03  PROOF         sender    HMAC, 32 bytes
//	0x04  SERVER_PROOF  receiver  HMAC, 32 bytes
//	0x05  MANIFEST      sender    JSON {"mode":"cold","files":["data.raw",…]}
//	0x06  READY         receiver  empty: every file is open (and based)
//	0x10  PASS_BEGIN    sender    phase name: disks, disks-again, final-sync
//	0x11  DATA          sender    u16 file, u64 offset, bytes
//	0x12  ZERO          sender    u16 file, u64 offset, u64 length
//	0x13  FILE_END      sender    u16 file, u64 size
//	0x14  PASS_END      sender    empty
//	0x15  PASS_OK       receiver  empty: the pass is written and fsynced
//	0x16  DONE          sender    empty (cold and suspended moves)
//	0x17  ACK           receiver  empty: everything is fsynced
//	0x20  MIG           sender    bytes of Cloud Hypervisor's request stream
//	0x21  MIG_RESP      receiver  one 16-byte Cloud Hypervisor response
//	0x7f  ERROR         either    reason, UTF-8; the sender of it then closes
//
// Integers are big-endian; "file" is an index into the manifest.
//
// Handshake. The sender opens with HELLO. The receiver closes the
// connection if it expects no such move (or it already has a session),
// otherwise it answers CHALLENGE. The sender answers PROOF =
// HMAC-SHA256(token, "foreman-move/1" | move_id | client nonce | server
// nonce | "client"), where every field is preceded by its length as a
// big-endian u32. The receiver checks it in constant time, closes on a
// mismatch, and otherwise claims the move (one session per move, ever)
// and answers SERVER_PROOF, the same HMAC with "server". The sender checks
// that before sending anything else. The receiver allows 10 s for the
// handshake and manifest.
//
// Manifest. The sender lists the files it will send and the mode. The
// receiver refuses (ERROR) unless the mode matches the expectation and the
// files are exactly the expected ones. Names are relative, clean, and stay
// under dir; the receiver opens every path component with O_NOFOLLOW, so a
// symlink anywhere in the staging directory fails the move. Files are
// created 0600 (directories 0700) and truncated; a file with a base is
// first made a sparse copy of the base.
//
// Disk passes. Each pass is PASS_BEGIN, then for every file in manifest
// order its DATA and ZERO frames and a FILE_END, then PASS_END, which the
// receiver answers with PASS_OK once every file has been truncated to its
// size and fsynced. Files are compared in 1 MiB blocks. The sender walks
// only the data extents of each file (SEEK_DATA/SEEK_HOLE, or the whole
// file where those aren't supported) plus every block the receiver holds
// data for, and keeps a SHA-256 of each block the receiver holds:
//
//   - a block that is all zeros (or a hole) is skipped, unless the
//     receiver holds data there, which gets a ZERO (the receiver punches
//     a hole, or writes zeros where it can't);
//   - a block whose hash matches what the receiver holds is skipped;
//   - anything else is sent as DATA.
//
// What the receiver holds starts out as nothing, or as the base file's
// blocks for a file with a base, so a first pass over a copy of the
// pristine image sends only the blocks that differ from it. Blocks are
// hashed zero-padded to 1 MiB past the end of the file, which is what
// the receiver holds after FILE_END truncates.
//
// Cold and suspended moves are one pass ("disks") and DONE; the receiver
// fsyncs, emits "received" and answers ACK, and the sender emits "sent".
//
// Live moves are two passes while the VM runs ("disks", "disks-again"),
// then the migration relay below, with a third pass ("final-sync") at the
// switchover. The move ends when Cloud Hypervisor's Complete is answered.
//
// # Live migration relay
//
// Cloud Hypervisor moves memory and device state but not disks, and its
// destination resumes the VM on its own. The source VMM connects to a
// unix socket this process listens on (destination_url "unix:<path>");
// the relay passes its request stream to the receiver inside MIG frames,
// and the receiver writes it to the destination VMM's unix socket and
// sends each response back as MIG_RESP. Both ends parse the stream (ch.go)
// and refuse anything a v54.1 sender wouldn't send. The source VMM sends
// State only after it has paused the VM, sent the last memory and
// released its disk locks, and the destination VMM opens the disks only
// when State arrives, so the sending relay holds State back, runs the
// final disk pass over the same connection, waits for PASS_OK, and only
// then passes State on. The receiving relay checks the final pass came
// first.
package move
