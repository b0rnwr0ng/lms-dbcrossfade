package Plugins::DBCrossfade::Plugin;

use strict;
use warnings;

use base qw(Slim::Plugin::Base);

use Errno qw(EAGAIN EWOULDBLOCK);
use IO::Handle;
use POSIX qw(:sys_wait_h O_RDONLY);

use Slim::Control::Request;
use Slim::Networking::Select;
use Slim::Player::Playlist;
use Slim::Player::Source;
use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::Prefs;

my $log = Slim::Utils::Log->addLogCategory({
    category     => 'plugin.dbcrossfade',
    defaultLevel => 'INFO',
    description  => 'PLUGIN_DBCROSSFADE',
});

my $prefs        = preferences('plugin.dbcrossfade');
my $server_prefs = preferences('server');

# Tracks in-flight ffmpeg jobs per player ID so rapid skipping cancels stale runs
my %active_jobs;

sub getDisplayName {
    return 'PLUGIN_DBCROSSFADE';
}

sub initPlugin {
    my $class = shift;
    $class->SUPER::initPlugin(@_);

    $prefs->init({
        enabled         => 1,
        threshold_db    => -18,
        min_fade        => 0,
        max_fade        => 10,
        scan_window     => 20,
        min_silence_dur => 0.5,
        skip_same_album => 1,
        ffmpeg_path     => 'ffmpeg',
    });

    if (main::WEBUI) {
        require Plugins::DBCrossfade::Settings;
        Plugins::DBCrossfade::Settings->new;
    }

    Slim::Control::Request::subscribe(\&_onNewSong, [['playlist'], ['newsong']]);
    $log->info('DBCrossfade initialized');
}

sub shutdownPlugin {
    Slim::Control::Request::unsubscribe(\&_onNewSong);
    for my $client_id (keys %active_jobs) {
        _cleanupJob($client_id, 1);
    }
}

sub _onNewSong {
    my $request = shift;
    my $client  = $request->client() || return;

    return unless $prefs->get('enabled');

    my $client_id = $client->id();
    _cleanupJob($client_id, 1);

    my $track = Slim::Player::Playlist::song($client) || return;
    my $url   = $track->url() || return;

    # Only analyze local files; leave remote streams untouched
    if ($url !~ m{^file://}i) {
        $log->debug("Skipping non-local track: $url");
        return;
    }

    if ($prefs->get('skip_same_album') && _isConsecutiveAlbumTrack($client, $track)) {
        $log->info(sprintf(
            '[%s] Consecutive album track next; disabling crossfade for gapless transition',
            $client->name()
        ));
        _applyCrossfade($client, 0);
        return;
    }

    my $path = Slim::Utils::Misc::pathFromFileURL($url);
    if (!$path || !-f $path) {
        $log->warn("Could not resolve local file path for: $url");
        return;
    }

    _spawnAnalysis($client, $track, $url, $path);
}

sub _isConsecutiveAlbumTrack {
    my ($client, $cur_track) = @_;

    my $cur_idx = Slim::Player::Source::playingSongIndex($client);
    my $count   = Slim::Player::Playlist::count($client);
    return 0 unless defined $cur_idx && ($cur_idx + 1) < $count;

    my $next_track = Slim::Player::Playlist::song($client, $cur_idx + 1);
    return 0 unless $next_track;

    return 0 unless $cur_track->can('albumid') && $next_track->can('albumid');

    my $cur_album  = $cur_track->albumid();
    my $next_album = $next_track->albumid();
    return 0 unless $cur_album && $next_album && $cur_album == $next_album;

    my $cur_disc  = $cur_track->disc()  || 1;
    my $next_disc = $next_track->disc() || 1;
    my $cur_num   = $cur_track->tracknum()  || 0;
    my $next_num  = $next_track->tracknum() || 0;

    return ($cur_disc == $next_disc && $cur_num > 0 && $next_num == $cur_num + 1) ? 1 : 0;
}

sub _spawnAnalysis {
    my ($client, $track, $url, $path) = @_;

    my $ffmpeg = $prefs->get('ffmpeg_path') || 'ffmpeg';

    my $threshold = $prefs->get('threshold_db');
    $threshold = -18 if !defined $threshold || $threshold !~ /^-?\d+(?:\.\d+)?$/;
    $threshold = -abs($threshold) if $threshold > 0;

    my $scan_win = $prefs->get('scan_window');
    $scan_win = 20 if !defined $scan_win || $scan_win !~ /^\d+(?:\.\d+)?$/ || $scan_win <= 0;

    my $min_dur = $prefs->get('min_silence_dur');
    $min_dur = 0.5 if !defined $min_dur || $min_dur !~ /^\d+(?:\.\d+)?$/ || $min_dur <= 0;

    my $track_secs = ($track->can('secs') && $track->secs()) ? $track->secs() : 0;
    my @seek_args  = ($track_secs > 0 && $track_secs <= $scan_win)
        ? ()
        : ('-sseof', "-$scan_win");

    my $filter = sprintf('asetpts=PTS-STARTPTS,silencedetect=n=%sdB:d=%s', $threshold, $min_dur);

    my @args = (
        '-hide_banner',
        '-loglevel', 'info',
        @seek_args,
        '-i', $path,
        '-vn', '-sn', '-dn',
        '-af', $filter,
        '-f', 'null',
        '-',
    );

    pipe(my $read_fh, my $write_fh) or do {
        $log->error("Failed to create pipe for ffmpeg: $!");
        return;
    };

    my $pid = fork();
    if (!defined $pid) {
        close($read_fh);
        close($write_fh);
        $log->error("Failed to fork ffmpeg: $!");
        return;
    }

    if ($pid == 0) {
        close($read_fh);
        my $wfd = fileno($write_fh);
        POSIX::dup2($wfd, 1);
        POSIX::dup2($wfd, 2);
        close($write_fh) if $wfd > 2;

        my $devnull = POSIX::open('/dev/null', O_RDONLY);
        if (defined $devnull) {
            POSIX::dup2($devnull, 0);
            POSIX::close($devnull) if $devnull > 2;
        }

        exec($ffmpeg, @args);
        POSIX::_exit(127);
    }

    close($write_fh);
    $read_fh->blocking(0);

    my $client_id = $client->id();
    $active_jobs{$client_id} = {
        pid    => $pid,
        fh     => $read_fh,
        url    => $url,
        client => $client,
        buf    => '',
    };

    Slim::Networking::Select::addRead($read_fh, sub {
        _onReadReady($client_id);
    });
}

sub _onReadReady {
    my ($client_id) = @_;
    my $job = $active_jobs{$client_id} || return;
    my $fh  = $job->{fh};

    my $chunk = '';
    my $bytes = sysread($fh, $chunk, 4096);

    if (!defined $bytes) {
        return if $! == EAGAIN || $! == EWOULDBLOCK;
        $log->warn("Read error from ffmpeg pipe: $!");
        _cleanupJob($client_id, 1);
        return;
    }

    if ($bytes > 0) {
        $job->{buf} .= $chunk;
        return;
    }

    # EOF reached: reap child and evaluate output
    my $output = $job->{buf};
    my $url    = $job->{url};
    my $client = $job->{client};
    _cleanupJob($client_id, 0);

    # Confirm the player is still playing the same track
    my $cur_track = Slim::Player::Playlist::song($client);
    return unless $cur_track && $cur_track->url() eq $url;

    my $tail_secs = _parseTailSeconds($output);
    my $fade_secs = _clampFade($tail_secs);

    $log->info(sprintf(
        '[%s] "%s" -> detected tail: %.2fs, setting crossfade: %ds',
        $client->name(),
        $cur_track->title() || $url,
        $tail_secs,
        $fade_secs,
    ));

    _applyCrossfade($client, $fade_secs);
}

sub _parseTailSeconds {
    my ($output) = @_;

    my ($last_start, $last_end, $last_dur, $total_analyzed);

    for my $line (split /[\r\n]+/, $output) {
        if ($line =~ /silence_start:\s*(-?[\d\.]+)/) {
            $last_start = $1 < 0 ? 0 : $1;
        }
        if ($line =~ /silence_end:\s*([\d\.]+)\s*\|\s*silence_duration:\s*([\d\.]+)/) {
            $last_end = $1;
            $last_dur = $2;
        }
        if ($line =~ /time=(\d+):(\d+):([\d\.]+)/) {
            $total_analyzed = ($1 * 3600) + ($2 * 60) + $3;
        }
    }

    $log->debug("ffmpeg parsed -> start=" . ($last_start // 'undef')
        . " end=" . ($last_end // 'undef')
        . " dur=" . ($last_dur // 'undef')
        . " total=" . ($total_analyzed // 'undef'));

    return 0 unless defined $last_start;

    # Case 1: Silence started and never ended before EOF (older ffmpeg builds)
    if (!defined $last_end || $last_end < $last_start) {
        return 0 unless defined $total_analyzed && $total_analyzed > $last_start;
        return $total_analyzed - $last_start;
    }

    # Case 2: ffmpeg flushed silence_end at EOF; verify it reaches the actual end of the track
    if (defined $total_analyzed) {
        return ($total_analyzed - $last_end <= 0.5) ? $last_dur : 0;
    }

    return 0;
}

sub _clampFade {
    my ($tail_secs) = @_;

    my $min_fade = $prefs->get('min_fade');
    $min_fade = 0 if !defined $min_fade || $min_fade !~ /^\d+$/;

    my $max_fade = $prefs->get('max_fade');
    $max_fade = 10 if !defined $max_fade || $max_fade !~ /^\d+$/;

#    my $rounded = int($tail_secs + 0.5);
    my $rounded = int($tail_secs);

    $rounded = $min_fade if $rounded < $min_fade;
    $rounded = $max_fade if $rounded > $max_fade;

    return $rounded;
}

sub _applyCrossfade {
    my ($client, $fade_secs) = @_;
    my $cprefs = $server_prefs->client($client);

    if ($fade_secs > 0) {
        $cprefs->set('transitionType', 1);          # 1 = Crossfade
        $cprefs->set('transitionDuration', $fade_secs);
    } else {
        $cprefs->set('transitionType', 0);          # 0 = None
        $cprefs->set('transitionDuration', 0);
    }
}

sub _cleanupJob {
    my ($client_id, $abort) = @_;
    my $job = delete $active_jobs{$client_id} || return;

    if ($job->{fh}) {
        Slim::Networking::Select::removeRead($job->{fh});
        close($job->{fh});
    }
    if ($job->{pid}) {
        kill('TERM', $job->{pid}) if $abort;
        waitpid($job->{pid}, WNOHANG);
    }
}
1;

