#!/usr/bin/env perl

use strict; use warnings;
use File::Basename;
use File::Path qw(make_path);
use Cwd;
use JSON::PP;
use File::Temp qw(tempfile);

# Ensure required parameters are provided
die "Usage: $0 <repo_id|url> [filename|glob] [target_dir]\n"
    unless @ARGV >= 1;

my $repo_id_or_url = $ARGV[0];
my $filename       = $ARGV[1];
my $target_dir     = $ARGV[2] // $ENV{MODELS_DIR} // Cwd::cwd();

my $hftoken = $ENV{HF_TOKEN};
my @curl_opts = (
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

# List all file paths in a repo's main branch via the HF tree API
sub list_repo_files {
    my ($repo) = @_;
    my @files;
    my $next = "https://huggingface.co/api/models/$repo/tree/main?recursive=true";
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
        push @files, map { $_->{path} } grep { ($_->{type} // '') eq 'file' } @$entries;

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

sub read_file_str {
    my ($path) = @_;
    open my $fh, '<', $path or return undef;
    local $/;
    my $content = <$fh>;
    close $fh;
    return $content;
}

sub write_file_str {
    my ($path, $content) = @_;
    open my $fh, '>', $path or die "Failed to write $path: $!\n";
    print $fh $content;
    close $fh or die "Failed to write $path: $!\n";
}

# Download one file (resolve URL $base_url) into $target_dir, resuming if possible
sub download_file {
    my ($label, $base_url, $target_dir) = @_;
    my $url       = "$base_url?download=true";
    my $b_fn      = basename($base_url);
    my $dest_path = "$target_dir/$b_fn";
    # Sidecar recording the ETag of the object being downloaded, so a partial
    # file is only resumed when it still matches the remote object.
    my $etag_path = "$dest_path.etag";
    my $hdr_log   = "$dest_path.hdr.tmp";
    push @TMP_FILES, $hdr_log;

    my $cdn_url;
    # Header check to get CDN URL
    {
        my ($ok, $headers, $e_c, $e_s) = capture_cmd('curl', '-qsSI', @curl_opts, $url);
        die "curl headers check failed with exit=$e_c,signal=$e_s\n" unless $ok;
        chomp($headers);

        # Extract Location (CDN URL)
        ($cdn_url) = ($headers =~ /^Location:\s*(https?:\/\/[^\r\n]+)/im);
        # Small files are served directly without a redirect to the CDN
        $cdn_url = $url unless length($cdn_url//"");
    }

    # Validate against CDN URL to ensure consistency
    my $cdn_etag;
    my $cdn_size;
    {
        my ($ok, $response_headers) = capture_cmd('curl', '-qsSLI', @curl_opts, $url);
        if(!$ok){
            print "Warning: could not validate CDN response for ETag/size check\n";
        } else {
            chomp($response_headers);
            while ($response_headers =~ /^(\S+):\s+(.+)$/gm) {
                my $name = lc($1);
                my $value = $2;
                chop($value);
                # always pick the last one, we use -L to curl to follow, and the last
                # one is the cdn real download link
                $cdn_etag = $value if $name eq 'etag';
                $cdn_size = $value if $name eq 'content-length';
            }
        }
    }
    $cdn_etag =~ s/"//g if defined $cdn_etag;
    print "Etag: " . ($cdn_etag // 'unknown') . ", size: " . ($cdn_size // 'unknown') . "\n";
    die "Remote size unknown for $url, cannot download or resume safely\n"
        unless defined $cdn_size;

    # Resume an existing file. Nothing on disk is ever deleted here: a file
    # that conflicts with the remote one is an error for the user to resolve.
    my $have = current_size($dest_path);
    if ($have > 0) {
        my $saved_etag = read_file_str($etag_path);
        chomp $saved_etag if defined $saved_etag;
        if (defined $saved_etag and (!defined $cdn_etag or $saved_etag ne $cdn_etag)) {
            die "Refusing to resume $dest_path: it was recorded from ETag $saved_etag but the remote ETag is "
                . ($cdn_etag // 'unknown') . ".\nMove the file and its .etag aside to download again.\n";
        }
        if ($have > $cdn_size) {
            die "Refusing to resume $dest_path: it is $have bytes, larger than the expected $cdn_size.\n"
                . "Move it aside to download again.\n";
        }
        if (defined $saved_etag) {
            print "Resuming $b_fn from byte $have of $cdn_size\n";
        } else {
            print "Resuming $b_fn from byte $have of $cdn_size (no ETag record, assuming it is this file)\n";
        }
    } else {
        unlink $etag_path;
    }
    if (defined $cdn_etag) {
        write_file_str($etag_path, "$cdn_etag\n");
    }

    # Download loop with retry and partial transfer detection
    my $max_attempts  = 5;
    my $attempts_left = $max_attempts;
    my $prev_size     = $have;
    my $interrupted   = 0;
    my @cmd = (
        'curl',
        '-qS',
        '--progress-bar',
        "--dump-header", $hdr_log,
        @curl_opts,
        '-C', '-',
        '-o', $dest_path,
        $cdn_url,
    );
    print "Downloading $b_fn from $label to '$dest_path'\n";
    while (current_size($dest_path) < $cdn_size and $attempts_left > 0){
        print "Downloading (attempt left $attempts_left)\n";
        my $r = system(@cmd);
        if($r == -1){
            die "problem running curl: $!\n";
        }
        my $e_c = $? >> 8;
        my $e_s = $? & 127;
        if($r != 0){
            if($e_s == 2) {
                # Ctrl-C pressed, keep the partial file for a later resume
                print "\nDownload interrupted by user.\n";
                $interrupted = 1;
                last;
            }
            die "curl failed with exit=$e_c,signal=$e_s and no data written\n"
                unless -f $dest_path;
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
            print "Download progress detected ($prev_size -> $file_size bytes), resetting retry counter\n";
            $attempts_left = $max_attempts;
        } else {
            $attempts_left--;
        }
        $prev_size = $file_size;
        print "Retrying download ($attempts_left attempts remaining)...\n"
            if $attempts_left > 0 and $file_size < $cdn_size;
    }

    my $final_size = current_size($dest_path);
    unlink $hdr_log if -f $hdr_log;
    if ($final_size == $cdn_size) {
        unlink $etag_path;
        print "Download finished $dest_path\n";
    } elsif ($interrupted) {
        print "Partial download kept at $dest_path ($final_size of $cdn_size bytes), rerun to resume\n";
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

# Ensure the target directory exists
unless(-d $target_dir){
    make_path($target_dir)
        or die "Failed to create directory $target_dir: $!\n";
}

if (!$is_url and $filename =~ /[*?\[]/) {
    # Glob: expand against the repo's file list, then download each match
    my $re = glob_to_regex($filename);
    my @matches = sort grep { $_ =~ $re } list_repo_files($repo_id_or_url);
    die "No files in $repo_id_or_url match '$filename'\n" unless @matches;

    my %seen;
    for my $path (@matches) {
        my $leaf = basename($path);
        die "Matches share the file name '$leaf'; refusing to overwrite\n" if $seen{$leaf}++;
    }

    print "Matched " . scalar(@matches) . " file(s) for '$filename' in $repo_id_or_url:\n";
    print "  $_\n" for @matches;
    for my $path (@matches) {
        download_file(
            $repo_id_or_url,
            "https://huggingface.co/$repo_id_or_url/resolve/main/" . uri_path($path),
            $target_dir,
        );
    }
} else {
    my $base_url = $is_url
        ? $repo_id_or_url
        : "https://huggingface.co/$repo_id_or_url/resolve/main/" . uri_path($filename);
    download_file($repo_id_or_url, $base_url, $target_dir);
}

END {
    for my $tmp (@TMP_FILES) {
        unlink $tmp if -f $tmp;
    }
}
