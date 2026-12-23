# System services

Boot with `zig build run -j1`. On an empty data disk `svc status` prints
`no services configured`. The test image uses a different PID 1.

## Start a log receiver at boot

Check the current file with `cat /data/services.conf` if you already
use services. **Applying the example replaces the entire configuration.**
Copy any entries you want to keep into the staging file first.

```sh
echo 'logs auto on-failure /bin/syslogd -O /data/messages' > /tmp/config
echo 'job manual never /bin/busybox sleep 90' >> /tmp/config
svc check /tmp/config
svc apply /tmp/config
svc status
logger -t startup hello
cat /data/messages
```

Wait for the receiver to bind `/dev/log` before sending. A running state
means PID 1 has forked the program. It does not guarantee readiness.
Use `cat /tmp/logs.log` to see errors from the receiver.

```sh
svc start job
svc restart job
svc stop job
svc status job
poweroff
```

Boot again. `svc status logs` should show a new running receiver and
`svc status job` should show zero starts. `cat /data/messages` still
contains the earlier message. A manual stop lasts until an explicit
start, a relevant configuration change or the next boot. To disable
automatic startup, change `auto` to `manual` and apply the file again.

## Configuration and failures

Each nonempty line contains a name, startup mode, restart policy and
an absolute program path followed by optional arguments. Lines beginning
with `#` are comments. Single or double quotes preserve spaces. The
parser performs no variable expansion, pipelines or redirection. Use
`/bin/sh -c '...'` explicitly for shell syntax. Keep programs in the
foreground. Each runs in a new session with input from `/dev/null` and
both output streams appended to `/tmp/NAME.log`.

| Setting | Behavior |
| --- | --- |
| `auto` / `manual` | Start when loaded or wait for `svc start NAME`. |
| `never` | Leave the service stopped after success or failed after an error. |
| `on-failure` | Restart on a nonzero exit, signal or launch failure. |
| `always` | Restart even after a successful exit. An explicit stop overrides this. |

After a short run PID 1 delays retries by 250, 500, 1000 and 2000 ms.
The fifth rapid exit leaves the service failed. A ten-second run or
a manual start resets the budget. Status includes the PID, number of
starts and last exit code. A signal appears as 128 plus its number.

Use up to eight unique names with at most 24 ASCII letters, digits,
hyphens or underscores, starting with a letter or digit. The UTF-8 file
limit is 3072 bytes. A command line takes up to 256 bytes and 13 words
including the executable. `svc check FILE` verifies syntax without
starting anything. `svc reload` reads the current file from disk.
Invalid input reports a line number where available and leaves running
services alone. An empty file removes all services.

See [service supervision](../userspace/processes.md#service-supervision)
for replacement, terminal recovery and shutdown behavior.
