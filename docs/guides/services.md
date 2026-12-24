# System services

Run `zig build run -j1`. On a new data disk `svc status` prints
`no services configured`. The self-test image has a different PID 1.

## Start a log receiver at boot

Read `/data/services.conf` if it exists. **Applying a file replaces
the entire configuration.** Copy any entries you want to keep into the
staging file first.

```sh
echo 'logs auto on-failure notify /bin/syslogd -O /data/messages' > /tmp/config
echo 'job manual never requires=logs /bin/busybox sleep 90' >> /tmp/config
svc check /tmp/config
svc apply /tmp/config
svc wait logs
logger -t startup hello
cat /data/messages
```

The receiver reports readiness after opening its output and binding the
socket. Allow time for the datagram to reach the file. Read `/tmp/logs.log`
for errors. Start the job now and on subsequent boots with

```sh
svc enable job
svc wait job
svc status
poweroff
```

On the next boot, `svc wait job` should report one start. The saved log
still contains the earlier message. Try `svc restart logs`, then
`svc wait job`. The job should now have two starts. Run `svc disable job`
to stop it and switch back to manual startup.

## Control a service

| Command | Result |
| --- | --- |
| `svc status [NAME]` | Show state, PID, starts, last exit code, policy and any unmet prerequisite. |
| `svc start NAME` | Request a start and clear the retry budget. |
| `svc stop NAME` | Stop the group and cancel pending restarts, including a blocked start. |
| `svc restart NAME` | Stop the old group, then start a new one when its requirements are met. |
| `svc enable NAME` | Change manual to automatic and request a start. |
| `svc disable NAME` | Change automatic to manual and stop the group. |
| `svc wait NAME` | Wait up to five seconds for a running service. Stopped or failed services return an error. |
| `svc check FILE` | Validate syntax and dependencies without starting programs or checking that they exist. |
| `svc apply FILE` | Validate, save the whole file and reconcile the active groups. |
| `svc reload` | Validate the file already on disk and reconcile the active groups. |

Start, stop and restart affect the current boot. Enable and disable edit
only the startup word, preserving comments and formatting. Repeating the
same mode leaves the current process alone. If the file on disk has changed,
review it and reload before editing a mode. An invalid update leaves
running services alone. Applying an empty file removes every service.

## Configuration and failures

Each nonempty line contains a name, startup mode, restart policy, optional
settings and an absolute program path followed by arguments. Lines beginning
with `#` are comments. Single or double quotes preserve spaces. Use
`/bin/sh -c '...'` explicitly for shell syntax. Keep programs in the
foreground. Each runs in a new session with input from `/dev/null` and
both output streams appended to `/tmp/NAME.log`.

| Setting | Behavior |
| --- | --- |
| `auto` / `manual` | Request startup when loaded or wait for a start command. |
| `never` | Leave the service stopped after success or failed after an error. |
| `on-failure` | Restart on a nonzero exit, signal or launch failure. |
| `always` | Restart even after a successful exit. An explicit stop overrides this. |
| `requires=a,b` | Wait for both named services to run. Names can refer to later lines. |
| `notify` | Stay in the starting state until this session reports readiness. |

Prerequisites keep their own startup rules. A manual prerequisite stays
stopped until requested. A blocked service shows `waiting-for=NAME`.
Losing a prerequisite stops running dependents throughout the chain.
They start again when all prerequisites are running unless an operator
has stopped them. Unknown names, duplicate requirements and cycles fail
validation with a line number.

Use `notify` only when the program supports it. A Zig program can call
[`cater.service.ready(env)`](../../userspace/sdk/service.zig) after initialization.
A child in the same session can run `svc ready NAME` at the same point.
PID 1 rejects acknowledgements from other sessions. After three seconds
without acknowledgement PID 1 kills the group and records 124. A successful
exit before readiness counts as a startup failure with code 125. Without
`notify`, running means the child has forked.

After a short run PID 1 delays retries by 250, 500, 1000 and 2000 ms.
The fifth rapid exit leaves the service failed. A ten-second run or
a manual start resets the budget. A signal appears as 128 plus its number.

Use up to eight unique names with at most 24 ASCII letters, digits,
hyphens or underscores, starting with a letter or digit. The UTF-8 file
limit is 3072 bytes. Each line allows 256 bytes and 16 words including
the service settings. See [service supervision](../userspace/processes.md#service-supervision)
for replacement, terminal recovery and shutdown behavior.
