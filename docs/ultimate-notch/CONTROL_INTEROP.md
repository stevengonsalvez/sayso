# Local Control interoperability

Local app access is off by default. Enable Desktop Control, then enable **Allow local app Control requests** in Command & Actions. Sayso opens an owner-only Unix socket at `~/Library/Application Support/SaysoNotch/Control/control.sock`. The socket accepts only same-user peers. General automation does not expose these Control operations.

With at least 15 GiB free for a local build, run `swift build -c release --product sayso-mcp` from the repository `macos` directory, then start `.build/release/sayso-mcp` as a local MCP stdio server. On this shared development machine, use the team's serialized build guard instead of an independent Swift build. Its tools are `observe`, `act`, and `run_task`. For example, send this line on stdin to request an observation:

```json
{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"observe","arguments":{}}}
```

Select the target app and keep a visible, key-capable Sayso Control window open for approval. Sayso returns `unavailable` when no approval host is available; it does not open a window automatically.

The result contains `approval_pending` and an approval token. Approve or deny the request in Sayso, then repeat the same tool call and arguments with the returned token in `approval`. This authorizes one request for the current target only. A separate local action review remains required for every executable action. A caller cannot set execution mode, grant approval, or bypass Control policy. Switching off local access cancels an active interop run and revokes outstanding requests.

After an approved `observe`, use its returned snapshot and opaque element IDs with `act` and action `press` or `focus`. A snapshot expires after 30 seconds and is consumed by an action attempt. `run_task` takes a goal, at most 4096 UTF-8 bytes, and follows the selected mode and planner consent. Jev tasks remain unavailable until Jev-specific accessibility sharing consent exists. Other cloud planners require their existing consent. Observation returns roles and titles, not focused values or screen frames. Protected and private targets are unavailable.

The socket protocol uses a four-byte big-endian length followed by UTF-8 JSON, with a 64 KiB maximum frame. The MCP stdio server uses newline-delimited JSON-RPC and forwards these requests to the separate socket.

Approval tokens expire after 60 seconds, are single-use, and bind to the request and current target. If approval expires or the target changes, start a fresh request and approve again. A late approval for an expired request cannot authorize a new request. Concurrent requests may return `busy`; finish or wait for expiry before retrying. Restart Sayso or toggle local access off and on if the socket is unavailable. Do not share approval tokens or expose the socket to remote clients.

The screenshots `macos/UITests/Screenshots/control-interop-before.png` and `control-interop-after.png` are sanitized native fixture captures. The fixture uses the same control text and layout as the production settings view. They are not live app or accessibility permission proof.
