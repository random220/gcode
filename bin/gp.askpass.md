# How gp supplies credentials through askpass

`gp` keeps decrypted credentials in memory and supplies them to Git and SSH on demand through local Unix domain sockets. The child environment contains the path to a temporary executable. The secret itself stays out of command-line arguments, environment variables, and temporary files.

Line numbers below refer to the version of `gp` reviewed when this guide was written.

## 1. What askpass does

Git and SSH can run an external executable when they need a password. Git uses `GIT_ASKPASS` and SSH uses `SSH_ASKPASS` to locate it. For example, Git effectively runs a command like this one.

```bash
/path/to/askpass "Password for 'https://x@github.com/random220/gcode':"
```

Git reads the answer from the helper's standard output and uses it as the password. For GitHub, that answer is a token.

## 2. The generated helper (lines 28–40)

`ASKPASS` is a string containing a template for a second Python program.

```python
ASKPASS = """#!/usr/bin/env python3
import socket
import sys
from pathlib import Path

prompt = sys.argv[1].strip()
if prompt{normalize} != {prompt}:
    sys.exit(1)
with socket.socket(socket.AF_UNIX) as client:
    client.connect(str(Path(__file__).with_name("ask")))
    with client.makefile("rb") as stream:
        sys.stdout.buffer.write(stream.read())
"""
```

`serve()` fills in the two placeholders with `.format()`. It uses `repr(prompt)` to produce a quoted Python string literal. For Git, it replaces `{normalize}` with an empty string, producing this check.

```python
if prompt != "Password for 'https://x@github.com/random220/gcode':":
    sys.exit(1)
```

For SSH, it inserts `.lower()` to make the comparison case-insensitive.

```python
if prompt.lower() != "om@76.236.30.161's password:":
    sys.exit(1)
```

Both checks strip surrounding whitespace first. An unexpected prompt makes the helper exit with status 1 before opening a connection.

For a matching prompt, the helper creates an `AF_UNIX` socket. `Path(__file__).with_name("ask")` replaces the executable's filename with `ask`, locating the socket beside the helper regardless of the current working directory.

`makefile("rb")` lets the helper read the connection as a binary stream. The call to `read()` waits until the server closes its end of the connection. The helper then copies the bytes to standard output for Git or SSH.

## 3. The credential server (lines 43–73)

`serve(secret, *, ssh=False)` is a context manager. Each call creates a private temporary directory with two entries.

```text
/tmp/gpull-a8x3k2pq/
├── ask         Unix domain socket
└── askpass     Generated Python executable
```

Keeping both outside the working tree lets the helper continue working even if a checkout replaces the script. The helper's mode is `0o700`, giving only its owner read, write, and execute permissions.

```python
with socket.socket(socket.AF_UNIX) as server:
    server.bind(path)
    server.listen()
    server.settimeout(0.25)
    stop = threading.Event()
```

`bind()` associates the socket with the filesystem path. `listen()` enables incoming connections. The quarter-second timeout lets the thread periodically check the shutdown event while waiting for a client.

```python
def respond():
    while not stop.is_set():
        try:
            conn, _ = server.accept()
            with conn:
                conn.sendall(secret.encode() + b"\n")
        except (socket.timeout, BrokenPipeError, ConnectionResetError):
            continue
```

The nested function captures `secret` from the surrounding scope through a Python closure. Each time a client connects, the server sends the encoded secret followed by a newline. Leaving `with conn:` closes that connection, signaling the end of the response to the helper. The loop then waits for another request.

```python
thread = threading.Thread(target=respond, daemon=True)
thread.start()
```

The background thread can answer requests while the main thread waits for Git or SSH to finish.

## 4. How everything fits together

```text
                    gp
                     │
              Decrypt credentials
                     │
             Start socket server
                     │
                     ├──────────────────────────┐
                     │                          │
                 Run Git                 Server thread
                     │                          │
              Needs password                    │
                     │                          │
             Execute askpass                    │
                     │                          │
                     ├──── connect to ask ─────►│
                     │                          │
                     │◄────── secret + \n ──────┤
                     │                          │
              Write to stdout                   │
                     │                          │
              Git authenticates                 │
```

This sequence can repeat throughout the session.

## 5. How yield controls the lifetime (lines 69–73 and 235–237)

The main program opens the Git credential server around the entire call to `sync()`.

```python
token, ssh = credentials()
with serve(token) as path:
    return sync(git_env(path), ssh, args.seconds)
```

Inside `serve()`, the following code runs after the thread starts.

```python
try:
    yield str(helper)
finally:
    stop.set()
    thread.join()
```

At `yield`, the context manager hands the executable's pathname to the caller as `path` and pauses. The background thread keeps running.

**The Git credential server stays available throughout the interactive Bash session.** At line 200, `sync()` starts a shell with the Git environment and waits for it to exit.

```python
return subprocess.call(["bash", "-i"], env=env)
```

That lets additional Git commands in the shell use the same helper. When `sync()` returns or raises an exception, the `finally` block signals the thread to stop and waits for it to finish. The enclosing context managers close the listening socket and remove the temporary directory.

## 6. Git and SSH configuration (lines 134–159)

| Setting | Git | SSH |
|---|---|---|
| Secret | GitHub token | SSH password |
| Helper path | `GIT_ASKPASS` | `SSH_ASKPASS` |
| Prompt comparison | Exact after trimming | Case-insensitive after trimming |
| Helper lifetime | Entire sync and interactive shell | SSH tunnel startup |
| Prompt behavior | `GIT_TERMINAL_PROMPT=0` disables terminal fallback | `SSH_ASKPASS_REQUIRE=force` forces askpass when prompting |

`git_env()` clears configured Git credential helpers, supplies the username `x`, and enables `credential.useHttpPath` so the prompt includes the repository path. The locale settings help keep prompt wording predictable.

If a tunnel is needed, `tunnel()` opens a separate `serve(password, ssh=True)` context with its own directory, socket, and thread. SSH uses `-f` to background itself after authentication. The helper can then shut down while the tunnel continues running. If no SSH password is configured, `BatchMode=yes` disables interactive prompting.

## 7. Security boundary

The prompt check helps prevent accidental responses to unexpected prompts. **Only the helper checks the prompt.** The server sends the secret to every client that can connect to its socket. It does not authenticate the client or receive the prompt.

The private directory restricts access by other ordinary Unix users. A process running under your own account could still obtain the credential while the server is active. Programs launched from the interactive shell inherit `GIT_ASKPASS`, which tells them where the helper lives.

The design limits accidental exposure through process arguments, environment listings, repository configuration, and plaintext temporary files. It assumes you trust other processes running under your Unix account during the session.
