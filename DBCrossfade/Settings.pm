package Plugins::DBCrossfade::Settings;

use strict;
use warnings;

use base qw(Slim::Web::Settings);

use Slim::Utils::Prefs;
use Slim::Web::HTTP::CSRF;

my $prefs = preferences('plugin.dbcrossfade');

sub name {
    return Slim::Web::HTTP::CSRF->protectName('PLUGIN_DBCROSSFADE');
}

sub page {
    return Slim::Web::HTTP::CSRF->protectURI('plugins/DBCrossfade/settings/basic.html');
}

sub prefs {
    return ($prefs, qw(
        enabled
        threshold_db
        min_fade
        max_fade
        scan_window
        min_silence_dur
        skip_same_album
        ffmpeg_path
    ));
}

sub handler {
    my ($class, $client, $params) = @_;

    if ($params->{saveSettings}) {
        $params->{pref_enabled}         = $params->{pref_enabled} ? 1 : 0;
        $params->{pref_skip_same_album} = $params->{pref_skip_same_album} ? 1 : 0;
    }

    return $class->SUPER::handler($client, $params);
}

1;

