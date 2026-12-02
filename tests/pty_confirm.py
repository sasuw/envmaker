"""Answer one interactive confirmation through a pseudo-terminal (test helper).

Usage: python3 -I tests/pty_confirm.py PROMPT HOOK ANSWER -- COMMAND [ARG ...]

Runs COMMAND with a new pseudo-terminal as stdin, stdout and stderr. When
PROMPT first appears, it runs HOOK (an executable path, or "-" for none) and
then types ANSWER. It prints the transcript and exits with COMMAND's status.
Every wait is bounded: on a timeout it kills only the child it started and
exits 124. Used by tests/envmaker_regression.sh to change the home directory
between the confirmation and the first unlink, on the real interactive path.
"""

import os
import select
import subprocess
import sys
import time

TIMEOUT_SECONDS = 60


def read_available(master, deadline):
    """Return the next chunk, or b"" at EOF; raise TimeoutError past deadline."""
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError
    ready, _, _ = select.select([master], [], [], min(remaining, 0.5))
    if not ready:
        return None
    try:
        return os.read(master, 4096)
    except OSError:  # Linux reports EIO once every slave descriptor is closed.
        return b""


def main(argv):
    if len(argv) < 5 or argv[3] != "--":
        print(__doc__.strip().splitlines()[2], file=sys.stderr)
        return 2
    prompt, hook, answer = argv[0].encode(), argv[1], argv[2].encode()
    command = argv[4:]
    master, slave = os.openpty()
    child = subprocess.Popen(command, stdin=slave, stdout=slave, stderr=slave,
                             start_new_session=True, close_fds=True)
    os.close(slave)
    transcript = b""
    answered = False
    deadline = time.monotonic() + TIMEOUT_SECONDS
    try:
        while True:
            chunk = read_available(master, deadline)
            if chunk is None:
                if child.poll() is not None and not answered:
                    break
                continue
            if chunk == b"":
                break
            transcript += chunk
            if not answered and prompt in transcript:
                if hook != "-":
                    subprocess.run([hook], check=True, timeout=TIMEOUT_SECONDS)
                os.write(master, answer)
                answered = True
        status = child.wait(timeout=max(1.0, deadline - time.monotonic()))
    except (TimeoutError, subprocess.TimeoutExpired):
        child.kill()
        child.wait()
        sys.stdout.write(transcript.decode("utf-8", "replace"))
        print("\npty_confirm: timed out", file=sys.stderr)
        return 124
    finally:
        os.close(master)
    sys.stdout.write(transcript.decode("utf-8", "replace"))
    if not answered:
        print("\npty_confirm: prompt never appeared", file=sys.stderr)
        return 125
    return status if status >= 0 else 128 - status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
