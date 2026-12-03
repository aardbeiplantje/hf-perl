#!/usr/bin/env perl

use strict; use warnings;
use File::Basename;
use File::Path qw(make_path);
use Cwd;

# Ensure required parameters are provided
die "Usage: $0 <repo_id|url> [filename] [target_dir]\n"
    unless @ARGV >= 1;

my $repo_id_or_url = $ARGV[0];
my $filename       = $ARGV[1];
my $target_dir     = $ARGV[2] // $ENV{MODELS_DIR} // Cwd::cwd();

# Construct the Hugging Face standard resolve URL
my $url = $repo_id_or_url;
unless($url =~ m/^https:\/\//){
    die "Missing valid url, or repo_id or filename\n"
        unless defined $repo_id_or_url and defined $filename;
    $url = "https://huggingface.co/$repo_id_or_url/resolve/main/$filename";
}
my $b_fn = basename($url);
$url .= "?download=true";

# Ensure the target directory exists
unless(-d $target_dir){
    make_path($target_dir)
        or die "Failed to create directory $target_dir: $!\n";
}

my $cdn_url;
my $hftoken = $ENV{HF_TOKEN};
my @curl_opts = (
    "--http1.1",
    "--connect-timeout",  "10",
    "--keepalive-time",    "5",
    "--tr-encoding",
    "--retry", "2",
    "--retry-delay", "2",
    ($hftoken?(
        '-H', "'Authorization: Bearer $hftoken'"
    ):()),
    "-H", "'Transfer-Encoding: chunked'",
);
my $dest_path = "$target_dir/$b_fn";
# Sidecar recording the ETag of the object being downloaded, so a partial
# file is only resumed when it still matches the remote object.
my $etag_path = "$dest_path.etag";

# Header check to get CDN URL, ETag and size
{
    my @head_cmd = (
        'curl',
        '-qsSI',
        @curl_opts,
        $url,
    );
    my $headers_cmd = join(" ", @head_cmd);
    my $headers = `$headers_cmd`;
    if ($! or $?){
        die "problem running curl headers check: $!\n" if $!;
        my $e_c = $? >> 8;
        my $e_s = $? & 127;
        die "curl headers check failed with exit=$e_c,signal=$e_s\n";
    }
    chomp($headers);

    # Extract Location (CDN URL)
    ($cdn_url) = ($headers =~ /^Location:\s*(https?:\/\/[^\r\n]+)/im);
    die "No CDN url when checking $url\n" unless length($cdn_url//"");
}

# Validate against CDN URL to ensure consistency
my $cdn_etag;
my $cdn_size;
{
    my @cdn_head_cmd = ('curl', '-qsSLI', @curl_opts, $url);
    my $cdn_headers = join(" ", @cdn_head_cmd);
    my $response_headers = `$cdn_headers`;
    if($! or $?){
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

# Helpers for resume bookkeeping
sub current_size {
    return ((-s $dest_path) // 0);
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

sub discard_partial {
    my ($reason) = @_;
    print "$reason; discarding partial download and starting over\n";
    unlink $dest_path, $etag_path;
}

# Decide whether an existing partial file can be resumed
my $have = current_size();
if ($have > 0) {
    my $saved_etag = read_file_str($etag_path);
    chomp $saved_etag if defined $saved_etag;
    if (!defined $cdn_etag or !defined $saved_etag or $saved_etag ne $cdn_etag) {
        discard_partial("Partial file does not match remote ETag");
        $have = 0;
    } elsif ($have > $cdn_size) {
        discard_partial("Partial file is larger than expected size $cdn_size");
        $have = 0;
    } else {
        print "Resuming $b_fn from byte $have of $cdn_size\n";
    }
}
if ($have == 0) {
    unlink $etag_path;
}
if (defined $cdn_etag) {
    write_file_str($etag_path, "$cdn_etag\n");
}

# Download loop with retry and partial transfer detection
my $hdr_log       = "$dest_path.hdr.tmp";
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
print "Downloading $b_fn from $repo_id_or_url to '$dest_path'\n";
while (current_size() < $cdn_size and $attempts_left > 0){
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
            # Server ignored the range request, a resume is impossible
            discard_partial("Server does not support resuming");
            $prev_size = 0;
            $attempts_left--;
            next;
        }
        die "curl failed with server error exit=$e_c,signal=$e_s\n"
            if $e_c == 23;
    }

    # Either a transient failure or a short transfer that curl reported as
    # successful; in both cases keep the partial file and retry if progressing.
    my $file_size = current_size();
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

my $final_size = current_size();
if ($final_size == $cdn_size) {
    unlink $etag_path;
    print "Download finished $dest_path\n";
} elsif ($interrupted) {
    print "Partial download kept at $dest_path ($final_size of $cdn_size bytes), rerun to resume\n";
    exit 130;
} else {
    die "Download incomplete: $final_size of $cdn_size bytes in $dest_path, partial file kept; rerun to resume\n";
}

END {
    unlink $hdr_log if $hdr_log and -f $hdr_log;
}
