# hf-perl

A simple Perl script to download files from Hugging Face.

## Usage

```bash
./hf.pl <repo_id> <filename> [target_dir]
```

Examples:

```bash
./hf.pl gpt2 gpt2.bin ./models
./hf.pl https://huggingface.co/gpt2/blob/main/gpt2.bin
./hf.pl Qwen/Qwen3-8B 'model-*.safetensors' ./models
```

A filename containing `*`, `?` or `[...]` is matched against the repo's files and every match is downloaded. Quote it so the shell does not expand it.

Set `HF_TOKEN` environment variable for authenticated downloads.

### Resume

Interrupted downloads are kept and resumed on the next run with an HTTP range request. Files are verified against the checksum the Hub publishes (SHA-256 for LFS files, git SHA-1 otherwise) when it is available. A file with the wrong size is removed and downloaded again. A file with the right size that fails verification is removed and downloaded once more. If the server does not support range requests, a partial file is kept and the run stops.

### Proxy

The script runs `curl` for every request, so it uses curl's standard proxy environment variables: `HTTPS_PROXY` (or `HTTP_PROXY`) and `NO_PROXY`. There is no proxy option in the script itself. At startup the script logs the proxy it will use, with any credentials masked.

```bash
HTTPS_PROXY=http://proxy.example.com:3128 ./hf.pl gpt2 config.json
```
