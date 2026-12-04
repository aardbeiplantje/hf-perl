# hf-perl

A Perl script for downloading files from Hugging Face with automatic retry and validation.

## Architecture

The script follows a simple three-phase process:

### Phase 1: URL Resolution
- Accepts `repo_id` (e.g., `gpt2`) or full URLs
- Constructs standard HF resolve URL: `https://huggingface.co/<repo>/resolve/main/<file>`
- Performs HEAD request (`resolve_cdn_url`) to get the CDN location from the redirect's `Location:` header; a relative `Location:` is left to curl to follow with `-L`
- Gets the expected size from a `-L` HEAD request on the resolve URL
- Looks up the file's checksum in the Hub's file listing (SHA-256 for LFS files, git SHA-1 otherwise) for verification
- Supports authenticated downloads via `HF_TOKEN` env var

### Phase 2: Download Loop
- Up to 5 attempts; the counter resets whenever the file grows, so a transfer that keeps making progress is not capped
- Uses curl's `-C -` flag for automatic partial download resumption, with `-qSL --progress-bar`
- Every curl call uses `-f` (fail on HTTP errors, so error bodies are never written to the file) and `-L` (follow redirects)
- Stalled connections are dropped by `--speed-limit 1 --speed-time 60` and retried
- Transient failures get `--retry 2 --retry-delay 2` (a fixed 2 s delay, not exponential)
- Logs HTTP headers to a temp file (`--dump-header`) for post-download validation
- A file whose size exceeds the remote size at the start is removed and downloaded again

## Key Design Decisions

**Why two curl invocations?** The HEAD check avoids downloading large files just to get the CDN URL. The actual download uses different options (`--progress-bar`, `--dump-header`).

**Signed CDN URLs expire.** The CDN URL returned by the Hub is signed and goes stale during long downloads. An HTTP error from the CDN (curl exit 22) is treated as a failed attempt, and the Hub is asked for a fresh URL before the next attempt. The download is not abandoned.

**Retry strategy:** Network errors and stalls (curl exit 18, 28, etc.) are retried with resume. HTTP errors refresh the URL and are retried within the same attempt limit. Server refusing range requests (exit 33) stops the run and keeps the partial file. Write errors (exit 23) stop the run.

**Validation approach:** Headers are captured in a temp file and parsed after download completes, avoiding complex signal handling during transfer. The finished file is checked against the Hub's checksum when one is published; a mismatch removes the file and downloads it once more.

## Edit

After editing a file, clean up trailing whitespace:

```bash
sed -i 's/[[:space:]]*$//' lib/Minijinja.xs
```

### AGENTS.md

Never auto update, only when requested.

## Git

Do not work on a feature branch unless explicitly asked. Commit directly to `main`.
