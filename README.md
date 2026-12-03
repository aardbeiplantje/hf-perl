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

Interrupted downloads are kept as `<file>` and resumed on the next run with an HTTP range request. A partial file is only resumed when its ETag (stored in `<file>.etag`) matches the remote object; otherwise it is discarded and downloaded from scratch. If the server does not support range requests, the download restarts from scratch.
