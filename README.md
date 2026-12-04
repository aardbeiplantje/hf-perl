# hf-perl

A simple Perl script to download files from Hugging Face.

## Usage

```bash
./hf.pl <repo_id> <filename> [target_dir]
```

Examples:

```bash
./hf.pl gpt2 gpt2.bin ./models
./hf.pl https://huggingface.co/gpt2/resolve/main/gpt2.bin
./hf.pl Qwen/Qwen3-8B 'model-*.safetensors' ./models
```

If `target_dir` is omitted, files go to `$MODELS_DIR` when it is set, otherwise to the current directory. The directory is created if it does not exist.

A filename containing `*`, `?` or `[...]` is matched against the repo's files and every match is downloaded. Quote it so the shell does not expand it.

Set `HF_TOKEN` environment variable for authenticated downloads.

### Resume and retries

Interrupted downloads are kept and resumed on the next run with an HTTP range request. Within a run, a failed transfer is retried and resumed from the bytes already on disk. The run gives up after 5 attempts in a row without progress; any progress resets the count. A stalled connection (under 1 byte/s for 60 seconds) counts as a failed attempt.

Signed CDN download links expire. If the CDN rejects a link during a long download, the script asks the Hub for a fresh one and retries.

Files are verified against the checksum the Hub publishes (SHA-256 for LFS files, git SHA-1 otherwise) when it is available. A file with the wrong size is removed and downloaded again. A file with the right size that fails verification is removed and downloaded once more. If the server does not support range requests, a partial file is kept and the run stops.

### Proxy

The script runs `curl` for every request, so it uses curl's standard proxy environment variables. It reads `https_proxy`, `HTTPS_PROXY`, `all_proxy` and `ALL_PROXY`, in that order of preference, and honours `no_proxy`/`NO_PROXY`. There is no proxy option in the script itself. At startup the script logs the proxy it will use, with any credentials masked.

```bash
HTTPS_PROXY=http://proxy.example.com:3128 ./hf.pl gpt2 config.json
```
