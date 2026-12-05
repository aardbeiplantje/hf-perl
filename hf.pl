#!/usr/bin/env perl

use strict; use warnings;
use File::Basename;
use File::Path qw(make_path);
use Cwd;
use JSON::PP;
use File::Temp qw(tempfile);
use Digest::SHA;
use POSIX qw(strftime);
use Getopt::Long qw(GetOptions);
use Pod::Usage;

# Timestamp prefix for log lines: "YYYY-MM-DD HH:MM:SS "
sub ts {
    return strftime("%Y-%m-%d %H:%M:%S ", localtime);
}

# Log which proxy curl will use for HTTPS requests, read from the same
# environment variables curl reads. Credentials in the URL are masked.
sub log_proxy {
    my ($name, $proxy);
    for my $var (qw(https_proxy HTTPS_PROXY all_proxy ALL_PROXY)) {
        if (defined $ENV{$var} and length $ENV{$var}) {
            ($name, $proxy) = ($var, $ENV{$var});
            last;
        }
    }
    if (defined $proxy) {
        $proxy =~ s{(://)[^/@]*@}{$1***@};
        print ts() . "[proxy] requests will be proxied via $proxy (from \$$name)\n";
    } else {
        print ts() . "[proxy] no proxy set, connecting directly\n";
    }
    my $no = $ENV{no_proxy} // $ENV{NO_PROXY};
    print ts() . "[proxy] no_proxy: $no\n" if defined $no and length $no;
}

# Options, then required parameters. Usage and the man page come from the POD below.
my %opt;
GetOptions(\%opt, 'help|h', 'man') or pod2usage(-exitval => 2, -verbose => 0);
pod2usage(-exitval => 0, -verbose => 1) if $opt{help};
pod2usage(-exitval => 0, -verbose => 2) if $opt{man};
pod2usage(-msg => "Missing repo_id or url", -exitval => 2, -verbose => 0)
    unless @ARGV >= 1;

my $repo_id_or_url = $ARGV[0];
my $filename       = $ARGV[1];
my $target_dir     = $ARGV[2] // $ENV{MODELS_DIR} // Cwd::cwd();

my $hftoken = $ENV{HF_TOKEN};
my @curl_opts = (
    "-f",
    "--http1.1",
    "--connect-timeout",  "10",
    "--keepalive-time",    "5",
    "--tr-encoding",
    "--retry", "2",
    "--retry-delay", "2",
    ($hftoken?(
        '-H', "Authorization: Bearer $hftoken"
    ):()),
    "-H", "Transfer-Encoding: chunked",
);

# Run a command (list form, no shell) and capture its stdout
sub capture_cmd {
    my @cmd = @_;
    open(my $fh, '-|', @cmd) or die "Failed to run $cmd[0]: $!\n";
    my $out = do { local $/; <$fh> };
    my $ok  = close($fh);
    return ($ok, $out // '', $? >> 8, $? & 127);
}

# Temp files to clean up on exit
our @TMP_FILES;

# Percent-encode a repo-relative path, keeping '/' as separator
sub uri_path {
    my ($path) = @_;
    $path =~ s{([^A-Za-z0-9\-._~/])}{sprintf("%%%02X", ord($1))}ge;
    return $path;
}

# Translate a shell-style glob (*, **, ?, [...]) into a regex on repo paths
sub glob_to_regex {
    my ($glob) = @_;
    my $re = '';
    my @c  = split //, $glob;
    for (my $i = 0; $i < @c; $i++) {
        my $ch = $c[$i];
        if ($ch eq '*') {
            if ($i + 1 < @c and $c[$i + 1] eq '*') {
                $re .= '.*';
                $i++;
            } else {
                $re .= '[^/]*';
            }
        } elsif ($ch eq '?') {
            $re .= '[^/]';
        } elsif ($ch eq '[') {
            my $end = index($glob, ']', $i + 1);
            if ($end < 0) {
                $re .= '\[';
            } else {
                my $class = substr($glob, $i + 1, $end - $i - 1);
                $class =~ s/^!/^/;
                $re .= "[$class]";
                $i = $end;
            }
        } else {
            $re .= quotemeta($ch);
        }
    }
    return qr/^$re$/;
}

sub read_file_str {
    my ($path) = @_;
    open my $fh, '<', $path or return undef;
    local $/;
    my $content = <$fh>;
    close $fh;
    return $content;
}

# List all files in a repo's main branch via the HF tree API. Each record
# carries the checksum the Hub publishes for the file.
sub list_repo_files {
    my ($repo) = @_;
    my @files;
    my $next = "https://huggingface.co/api/models/$repo/tree/main?recursive=true";
    print ts() . "[listing] fetching file list of $repo\n";
    while (defined $next) {
        my ($hdr_fh, $hdr_file) = tempfile(UNLINK => 1);
        close $hdr_fh;
        my @cmd = (
            'curl', '-qsS', '-fL', '-D', $hdr_file,
            '--http1.1', '--connect-timeout', '10',
            ($hftoken ? ('-H', "Authorization: Bearer $hftoken") : ()),
            $next,
        );
        open(my $fh, '-|', @cmd) or die "Failed to run curl: $!\n";
        my $body = do { local $/; <$fh> };
        close($fh) or die "Failed to list files of $repo from $next (exit=" . ($? >> 8) . ")\n";
        die "Empty response listing files of $repo\n" unless defined $body;
        my $entries = decode_json($body);
        die "Unexpected response listing files of $repo\n" unless ref $entries eq 'ARRAY';
        push @files, map {
            +{
                path    => $_->{path},
                size    => $_->{size},
                sha256  => ($_->{lfs} // {})->{oid},   # LFS files: SHA-256 of content
                git_oid => $_->{oid},                  # others: git blob SHA-1
            }
        } grep { ($_->{type} // '') eq 'file' } @$entries;

        # Headers of every followed redirect are in the file; use the last block
        my $hdr_text = read_file_str($hdr_file) // '';
        my @blocks   = grep { length } split /\r?\n\r?\n/, $hdr_text;
        my $last_hdr = @blocks ? $blocks[-1] : '';
        ($next) = $last_hdr =~ /<([^>]+)>;\s*rel="next"/i;
    }
    return @files;
}

sub current_size {
    my ($path) = @_;
    return ((-s $path) // 0);
}

# Check a complete file against the checksum the Hub publishes for it.
# Returns undef if no checksum is known, 0 on mismatch, or a description on success.
# Feed a file into a digest in chunks, logging progress every 10%
sub digest_file {
    my ($digest, $path, $label) = @_;
    my $total = -s $path // 0;
    open(my $fh, '<:raw', $path) or die "Failed to read $path: $!\n";
    my ($done, $next_mark, $buf) = (0, 10, '');
    while (my $n = read($fh, $buf, 8 * 1024 * 1024)) {
        $digest->add($buf);
        $done += $n;
        my $pct = $total ? int($done * 100 / $total) : 100;
        while ($pct >= $next_mark and $next_mark <= 100) {
            print ts() . "[checksum] $label $next_mark%\n";
            $next_mark += 10;
        }
    }
    close($fh);
    print ts() . "[checksum] $label 100%\n" if $next_mark <= 100;
    return $digest;
}

# Check a complete file against the checksum the Hub publishes for it.
# Returns undef if no checksum is known, 0 on mismatch, or a description on success.
sub verify_file {
    my ($path, $info) = @_;
    return undef unless $info and (defined $info->{sha256} or defined $info->{git_oid});
    if (defined $info->{sha256}) {
        my $got = digest_file(Digest::SHA->new(256), $path, 'SHA-256')->hexdigest;
        return $got eq lc $info->{sha256} ? "sha256 ok" : 0;
    }
    # git blob hash: the header "blob <size>\0" is hashed before the content
    my $d = Digest::SHA->new(1);
    $d->add("blob " . (-s $path) . "\0");
    my $got = digest_file($d, $path, 'git SHA-1')->hexdigest;
    return $got eq lc $info->{git_oid} ? "git sha1 ok" : 0;
}

# Ask the Hub where the file really is. The resolve URL redirects to a signed
# CDN URL that expires, so call this again whenever a fresh one is needed.
sub resolve_cdn_url {
    my ($url) = @_;
    print ts() . "[headers] requesting $url\n";
    my ($ok, $headers, $e_c, $e_s) = capture_cmd('curl', '-qsSI', @curl_opts, $url);
    die "curl headers check failed with exit=$e_c,signal=$e_s\n" unless $ok;
    chomp($headers);

    # Extract Location (CDN URL)
    my ($cdn_url) = ($headers =~ /^Location:\s*(https?:\/\/[^\r\n]+)/im);
    # Small files are served directly without a redirect to the CDN
    $cdn_url = $url unless length($cdn_url//"");
    print ts() . "[headers] " . ($cdn_url eq $url
        ? "no redirect, downloading from the resolve URL\n"
        : "redirected to a CDN location\n");
    return $cdn_url;
}

# Download one file (resolve URL $base_url) into $target_dir, resuming an
# existing partial file. $expect is the Hub's checksum record (or undef).
# Nothing on disk is deleted here.
sub download_file {
    my ($label, $base_url, $target_dir, $expect, $is_retry) = @_;
    my $url       = "$base_url?download=true";
    my $b_fn      = basename($base_url);
    my $dest_path = "$target_dir/$b_fn";
    my $hdr_log   = "$dest_path.hdr.tmp";
    push @TMP_FILES, $hdr_log;

    my $cdn_url = resolve_cdn_url($url);

    # Validate against CDN URL to get the expected size
    my $cdn_size;
    {
        my ($ok, $response_headers) = capture_cmd('curl', '-qsSLI', @curl_opts, $url);
        if(!$ok){
            print ts() . "Warning: could not validate CDN response for size check\n";
        } else {
            chomp($response_headers);
            while ($response_headers =~ /^(\S+):\s+(.+)$/gm) {
                my $name = lc($1);
                my $value = $2;
                chop($value);
                # always pick the last one, we use -L to curl to follow, and the last
                # one is the cdn real download link
                $cdn_size = $value if $name eq 'content-length';
            }
        }
    }
    print ts() . "[size] remote size: " . ($cdn_size // 'unknown') . " bytes\n";
    die "Remote size unknown for $url, cannot download or resume safely\n"
        unless defined $cdn_size;

    # A file of the wrong size cannot be right: remove it and start over.
    # A smaller file is a partial download and is resumed.
    my $have = current_size($dest_path);
    if ($have > $cdn_size) {
        print ts() . "$dest_path is $have bytes, expected $cdn_size; removing it\n";
        unlink $dest_path;
        $have = 0;
    }
    if ($have == $cdn_size) {
        print ts() . "[range] local file already has the expected size, nothing to download\n";
    } elsif ($have > 0) {
        print ts() . "[range] local partial file has $have of $cdn_size bytes, requesting bytes=$have-\n";
    } else {
        print ts() . "[range] no local file, requesting the whole file\n";
    }

    # Download loop with retry and partial transfer detection
    my $max_attempts  = 5;
    my $attempts_left = $max_attempts;
    my $prev_size     = $have;
    my $interrupted   = 0;
    # Rebuilt for every attempt, so a refreshed CDN URL is used
    my $build_cmd = sub {
        return (
            'curl',
            '-qSL',
            '--progress-bar',
            # give up on a stalled connection (under 1 byte/s for 60s) and retry
            '--speed-limit', '1',
            '--speed-time', '60',
            "--dump-header", $hdr_log,
            @curl_opts,
            '-C', '-',
            '-o', $dest_path,
            $cdn_url,
        );
    };
    my $refresh_url = 0;
    print ts() . "[download] $b_fn from $label to '$dest_path'\n";
    while (current_size($dest_path) < $cdn_size and $attempts_left > 0){
        print ts() . "[download] attempt, retries left: $attempts_left\n";
        my @cmd = $build_cmd->();
        my $r = system(@cmd);
        if($r == -1){
            die "problem running curl: $!\n";
        }
        my $e_c = $? >> 8;
        my $e_s = $? & 127;
        if($r != 0){
            if($e_s == 2) {
                # Ctrl-C pressed, keep the partial file for a later resume
                print ts() . "\n[download] interrupted by user.\n";
                $interrupted = 1;
                last;
            }
            if($e_c == 22) {
                # --fail: HTTP error from the CDN, usually an expired signed URL.
                # Get a fresh URL before the next attempt. Counts as a failed attempt.
                print ts() . "[download] HTTP error from the CDN, will request a fresh download URL\n";
                $refresh_url = 1;
            } else {
                die "curl failed with exit=$e_c,signal=$e_s and no data written\n"
                    unless -f $dest_path;
            }
            if($e_c == 33) {
                # Server ignored the range request, so the partial cannot be resumed.
                # Keep it: the user decides whether to move it aside.
                die "Server does not support resuming $dest_path; the partial file was kept. "
                    . "Move it aside to download again.\n";
            }
            die "curl failed with server error exit=$e_c,signal=$e_s\n"
                if $e_c == 23;
        }

        # Either a transient failure or a short transfer that curl reported as
        # successful; in both cases keep the partial file and retry if progressing.
        my $file_size = current_size($dest_path);
        if($file_size > $prev_size){
            print ts() . "[download] progress detected ($prev_size -> $file_size bytes), resetting retry counter\n";
            $attempts_left = $max_attempts;
        } else {
            $attempts_left--;
        }
        $prev_size = $file_size;
        if ($refresh_url and $attempts_left > 0 and $file_size < $cdn_size) {
            $cdn_url = resolve_cdn_url($url);
        }
        $refresh_url = 0;
        print ts() . "[download] retrying ($attempts_left attempts remaining)...\n"
            if $attempts_left > 0 and $file_size < $cdn_size;
    }

    my $final_size = current_size($dest_path);
    unlink $hdr_log if -f $hdr_log;
    if ($final_size == $cdn_size) {
        if ($expect) {
        print ts() . "[checksum] computing " . ($expect->{sha256} ? "SHA-256" : "git SHA-1")
            . " of $dest_path\n";
    }
    my $check = verify_file($dest_path, $expect);
    print ts() . "[checksum] " . (defined $check ? ($check ? "match" : "MISMATCH") : "skipped, no published checksum") . "\n";
        if (defined $check and !$check) {
            # Right size but wrong content: a bad file. Remove it and download once more.
            print ts() . "Checksum mismatch for $dest_path (expected "
                . ($expect->{sha256} // $expect->{git_oid}) . "), removing the bad file\n";
            unlink $dest_path;
            die "Checksum still mismatches after re-download: $dest_path\n" if $is_retry;
            return download_file($label, $base_url, $target_dir, $expect, 1);
        }
        print ts() . "[download] finished $dest_path" . (defined $check ? " ($check)" : " (no checksum available)") . "\n";
    } elsif ($interrupted) {
        print ts() . "[download] partial kept at $dest_path ($final_size of $cdn_size bytes), rerun to resume\n";
        exit 130;
    } else {
        die "Download incomplete: $final_size of $cdn_size bytes in $dest_path, partial file kept; rerun to resume\n";
    }
}

# ---- main ----

my $is_url = $repo_id_or_url =~ m{^https://};
unless ($is_url) {
    die "Missing valid url, or repo_id or filename\n"
        unless defined $repo_id_or_url and defined $filename;
}

log_proxy();

# Ensure the target directory exists
unless(-d $target_dir){
    make_path($target_dir)
        or die "Failed to create directory $target_dir: $!\n";
}

if (!$is_url and $filename =~ /[*?\[]/) {
    # Glob: expand against the repo's file list, then download each match
    my $re = glob_to_regex($filename);
    my @matches = sort { $a->{path} cmp $b->{path} }
        grep { $_->{path} =~ $re } list_repo_files($repo_id_or_url);
    die "No files in $repo_id_or_url match '$filename'\n" unless @matches;

    my %seen;
    for my $rec (@matches) {
        my $leaf = basename($rec->{path});
        die "Matches share the file name '$leaf'; refusing to overwrite\n" if $seen{$leaf}++;
    }

    print ts() . "[listing] matched " . scalar(@matches) . " file(s) for '$filename' in $repo_id_or_url:\n";
    print ts() . "  $_->{path}\n" for @matches;
    for my $rec (@matches) {
        download_file(
            $repo_id_or_url,
            "https://huggingface.co/$repo_id_or_url/resolve/main/" . uri_path($rec->{path}),
            $target_dir,
            $rec,
        );
    }
} else {
    my $base_url = $is_url
        ? $repo_id_or_url
        : "https://huggingface.co/$repo_id_or_url/resolve/main/" . uri_path($filename);

    # Look up the Hub's checksum for the file; without it the download is not verified
    my $info;
    unless ($is_url) {
        my @all = eval { list_repo_files($repo_id_or_url) };
        if ($@) {
            print ts() . "Warning: could not fetch checksums, download will not be verified: $@";
        } else {
            ($info) = grep { $_->{path} eq $filename } @all;
        }
    }
    download_file($repo_id_or_url, $base_url, $target_dir, $info);
}

END {
    for my $tmp (@TMP_FILES) {
        unlink $tmp if -f $tmp;
    }
}

__END__

=head1 NAME

hf.pl - download files from the Hugging Face Hub, with resume and verification

=head1 SYNOPSIS

  hf.pl [options] <repo_id|url> [filename|glob] [target_dir]

  hf.pl gpt2 gpt2.bin ./models
  hf.pl https://huggingface.co/gpt2/resolve/main/gpt2.bin
  hf.pl Qwen/Qwen3-8B 'model-*.safetensors' ./models

=head1 DESCRIPTION

B<hf.pl> downloads one file, or every file matching a glob, from a Hugging
Face model repository. Downloads are resumed from the bytes already on disk,
retried after transient failures, and checked against the checksum the Hub
publishes for the file.

The script calls L<curl(1)> for every request, so curl's proxy settings apply.

=head1 OPTIONS

=over 4

=item B<-h>, B<--help>

Print a short usage summary and exit.

=item B<--man>

Print this manual page and exit.

=back

=head1 ARGUMENTS

=over 4

=item B<repo_id|url>

A repository id such as C<gpt2> or C<Qwen/Qwen3-8B>, or a full
C<https://> URL to a resolve link. A URL is downloaded as given, without a
filename argument.

=item B<filename|glob>

The file to download, relative to the repository root, such as
C<config.json> or C<subdir/model.bin>. A name containing C<*>, C<?> or
C<[...]> is matched against the repository's file list and every match is
downloaded. Quote it so the shell does not expand it. Required for a repo id.

=item B<target_dir>

Directory to write into. Created if missing. Defaults to C<$MODELS_DIR> when
set, otherwise the current directory.

=back

=head1 ENVIRONMENT

=over 4

=item B<HF_TOKEN>

Access token for authenticated downloads and higher rate limits.

=item B<MODELS_DIR>

Default target directory when none is given.

=item B<https_proxy>, B<HTTPS_PROXY>, B<all_proxy>, B<ALL_PROXY>

Proxy for requests, in that order of preference. The proxy used is logged at
startup with any credentials masked.

=item B<no_proxy>, B<NO_PROXY>

Hosts to connect to directly.

=back

=head1 BEHAVIOUR

=over 4

=item *

A file that is interrupted is kept and resumed on the next run with an HTTP
range request.

=item *

A failed transfer is retried from the bytes already on disk. The run gives up
after 5 attempts in a row without progress; any progress resets the count.

=item *

A stalled connection (under 1 byte/s for 60 seconds) counts as a failed
attempt.

=item *

An HTTP error from the CDN, usually an expired signed link, makes the script
ask the Hub for a fresh link before the next attempt.

=item *

A file larger than the remote size is removed and downloaded again. A file of
the right size that fails its checksum is removed and downloaded once more.

=item *

If the server does not support range requests, the partial file is kept and
the run stops. Move the partial file aside to download again.

=back

=head1 EXIT STATUS

=over 4

=item B<0>

Success.

=item B<2>

Bad command line.

=item B<130>

Interrupted with Ctrl-C. The partial file is kept.

=item other

An error was reported on standard error, such as an HTTP error for a missing
file, or an incomplete download that can be resumed.

=back

=head1 EXAMPLES

Download one file into F<./models>:

  hf.pl gpt2 gpt2.bin ./models

Download all safetensors shards:

  hf.pl Qwen/Qwen3-8B 'model-*.safetensors' ./models

Download through a proxy:

  HTTPS_PROXY=http://proxy.example.com:3128 hf.pl gpt2 config.json

=head1 SEE ALSO

L<curl(1)>

=cut
