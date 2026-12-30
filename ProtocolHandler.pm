package Plugins::TIDAL::ProtocolHandler;

use strict;

use Async::Util;
use JSON::XS qw(decode_json);
use URI::Escape qw(uri_escape_utf8);
use Scalar::Util qw(blessed);
use MIME::Base64 qw(encode_base64 decode_base64);

use Slim::Utils::Cache;
use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;

use Plugins::TIDAL::Plugin;
use Plugins::TIDAL::API;

use base qw(Slim::Player::Protocols::HTTPS);

my $prefs = preferences('plugin.tidal');
my $serverPrefs = preferences('server');
my $log = logger('plugin.tidal');
my $cache = Slim::Utils::Cache->new;

# Hi-Res FLAC is only delivered as MPEG-DASH. Servers with native DASH support
# (LMS-Community/slimserver#1743) can play it; others get CD quality instead.
use constant CAN_DASH => eval { require Slim::Player::Protocols::DASH; 1 } || 0;

sub canHiRes { CAN_DASH }

sub _isDash {
	my $song = shift;
	return blessed $song && $song->pluginData('dashManifest');
}

# the MPD document of a FLAC DASH answer we can play, if it is one
sub _dashManifest {
	my $result = shift;

	return unless CAN_DASH && ref $result && ($result->{manifestMimeType} || '') eq 'application/dash+xml';

	my $manifest = decode_base64($result->{manifest} || '');
	return $manifest if $manifest =~ /codecs\s*=\s*["']flac["']/i;
	return;
}

# https://tidal.com/browse/track/95570766
# https://tidal.com/browse/album/95570764
# https://tidal.com/browse/playlist/5a36919b-251c-4fa7-802c-b659aef04216
my $URL_REGEX = qr{^https://(?:\w+\.)?tidal.com/(?:browse/)?(track|playlist|album|artist|mix)/([a-z\d-]+)}i;
my $URI_REGEX = qr{^(?:tidal|wimp)://(playlist|album|artist|mix|):?([0-9a-z-]+)}i;
Slim::Player::ProtocolHandlers->registerURLHandler($URL_REGEX, __PACKAGE__);
Slim::Player::ProtocolHandlers->registerURLHandler($URI_REGEX, __PACKAGE__);

# many method do not need override like isRemote, shouldLoop ...
sub canSkip { 1 }	# where is this called?
sub canSeek { 1 }

sub getFormatForURL {
	my ($class, $url) = @_;
	return if $url =~ m{^(?:tidal|wimp)://.+:.+};
	return Plugins::TIDAL::API::getFormat();
}

sub formatOverride {
	my ($class, $song) = @_;
	my $format = $song->pluginData('format') || Plugins::TIDAL::API::getFormat;
	return $format =~ s/mp4/aac/r;
}

# some TIDAL streams are compressed in a way which causes stutter on ip3k based players
sub forceTranscode {
	my ($self, $client, $format) = @_;
	return $format eq 'flc' && $client->model =~ /squeezebox|boom|transporter|receiver/;
}

sub trackGain {
	my ($class, $client, $url) = @_;

	return unless $client && blessed $client;
	return unless $serverPrefs->client($client)->get('replayGainMode');

	my $trackId = getId($url);
	my $meta = $cache->get( 'tidal_meta_' . ($trackId || '') );

	return unless ref $meta && defined $meta->{replay_gain} && defined $meta->{peak};

	# TODO - try to get album gain information?

	my $gain = Slim::Player::ReplayGain::preventClipping($meta->{replay_gain}, $meta->{peak});
	main::DEBUGLOG && $log->is_debug && $log->debug("Net replay gain: $gain");

	return $gain;
}

# To support remote streaming (synced players), we need to subclass Protocols::HTTP
sub new {
	my $class  = shift;
	my $args   = shift;

	my $client = $args->{client};

	my $song      = $args->{song};

	if (_isDash($song)) {
		return Slim::Player::Protocols::DASH->new({
			%$args,
			manifest => $song->pluginData('dashManifest'),
		});
	}

	my $streamUrl = $song->streamUrl() || return;

	main::DEBUGLOG && $log->debug( 'Remote streaming TIDAL track: ' . $streamUrl );

	my $sock = $class->SUPER::new( {
		url     => $streamUrl,
		song    => $args->{song},
		client  => $client,
	} ) || return;

	return $sock;
}

# Hi-Res (DASH) tracks are streamed by the server: the player can't fetch the
# segments, and seeking is done by time
sub canDirectStreamSong {
	my ($class, $client, $song) = @_;
	return Slim::Player::Protocols::DASH->canDirectStreamSong($client, $song) if _isDash($song);
	return $class->SUPER::canDirectStreamSong($client, $song);
}

sub getSeekData {
	my ($class, $client, $song, $newtime) = @_;
	return Slim::Player::Protocols::DASH->getSeekData($client, $song, $newtime) if _isDash($song);
	return $class->SUPER::getSeekData($client, $song, $newtime);
}

sub getSeekDataByPosition {
	my ($class, $client, $song, $bytesReceived) = @_;
	return Slim::Player::Protocols::DASH->getSeekDataByPosition($client, $song, $bytesReceived) if _isDash($song);
	return $class->SUPER::getSeekDataByPosition($client, $song, $bytesReceived);
}

# Avoid scanning
sub scanUrl {
	my ( $class, $url, $args ) = @_;
	$args->{cb}->( $args->{song}->currentTrack() );
}

# Source for AudioScrobbler
sub audioScrobblerSource {
	my ( $class, $client, $url ) = @_;

	# P = Chosen by the user
	return 'P';
}

sub explodePlaylist {
	my ( $class, $client, $url, $cb ) = @_;

	my ($type, $id) = $url =~ $URL_REGEX;

	if ( !($type && $id) ) {
		($type, $id) = $url =~ $URI_REGEX;
	}

	if ($id) {
		return $cb->( [ $url ] ) if !$type;

		return $cb->( [ "tidal://$id." . Plugins::TIDAL::API::getFormat() ] ) if $type eq 'track';

		my $method;
		my $params = { id => $id };

		if ($type eq 'playlist') {
			$method = \&Plugins::TIDAL::Plugin::getPlaylist;
			$params = { uuid => $id };
		}
		elsif ($type eq 'album') {
			$method = \&Plugins::TIDAL::Plugin::getAlbum;
		}
		elsif ($type eq 'artist') {
			$method = \&Plugins::TIDAL::Plugin::getArtistTopTracks;
		}
		elsif ($type eq 'mix') {
			$method = \&Plugins::TIDAL::Plugin::getMix;
		}

		$method->($client, $cb, {}, $params);
		main::INFOLOG && $log->is_info && $log->info("Getting $url: method: $method, id: $id");
	}
	else {
		$cb->([]);
	}
}

sub _gotTrackError {
	my ( $error, $errorCb ) = @_;
	main::DEBUGLOG && $log->debug("Error during getTrackInfo: $error");
	$errorCb->($error);
}

sub getNextTrack {
	my ( $class, $song, $successCb, $errorCb ) = @_;
	my $client = $song->master();
	my $url = $song->track()->url;

	# Get track URL for the next track
	my $trackId = getId($url);

	if (!$trackId) {
		$log->error("can't get trackId");
		return;
	}

	my $quality = $prefs->get('quality');
	$quality = 'LOSSLESS' if $quality eq 'HI_RES_LOSSLESS' && !CAN_DASH;

	Async::Util::achain(
		steps => [
			sub {
				my ($result, $acb) = @_;

				Plugins::TIDAL::Plugin::getAPIHandler($client)->getTrackUrl(sub {
					$acb->($_[0])
				}, $trackId, {
					audioquality => $quality,
					playbackmode => 'STREAM',
					assetpresentation => 'FULL',
				});
			},
			sub {
				my ($result, $acb) = @_;

				if ($quality =~ /^HI_RES/ && !(ref $result && ($result->{manifestMimeType} || '') =~ m|application/vnd.tidal.bt|) && !_dashManifest($result)) {
					my $mime = ref $result && $result->{manifestMimeType} || 'no answer';
					$log->warn("failed to get streamable HiRes track ($url - $mime), trying regular CD quality instead");

					# a refused request may mean the Hi-Res token is no longer valid
					Plugins::TIDAL::Plugin::getAPIHandler($client)->forgetPlaybackToken unless ref $result;

					Plugins::TIDAL::Plugin::getAPIHandler($client)->getTrackUrl(sub {
						$acb->($_[0])
					}, $trackId, {
						audioquality => 'LOSSLESS',
						playbackmode => 'STREAM',
						assetpresentation => 'FULL',
					});

					return;
				}

				$acb->($result);
			},
		],
		cb => sub {
			my ($response, $error) = @_;

			$error = "failed to get track info" if !$response && !$error;

			return _gotTrackError($error, $errorCb) if $error;

			$song->pluginData(dashManifest => undef);

			if (my $manifest = _dashManifest($response)) {
				$song->pluginData(dashManifest => $manifest);
				$song->pluginData(format => 'flc');
				$song->streamUrl($url);

				my $track = $song->track;
				$track->channels(2);
				$track->samplerate($response->{sampleRate}) if $response->{sampleRate};
				$track->samplesize($response->{bitDepth}) if $response->{bitDepth};

				if ($response->{bitDepth} && $response->{sampleRate}) {
					$song->pluginData(bitrate => sprintf('%s-bit/%skHz', $response->{bitDepth}, $response->{sampleRate} / 1000));
				}

				$client->currentPlaylistUpdateTime( Time::HiRes::time() );
				Slim::Control::Request::notifyFromArray( $client, [ 'newmetadata' ] );
				return $successCb->();
			}

			if ($response->{manifestMimeType} !~ m|application/vnd.tidal.bt|) {
				return _gotTrackError("only plays streams $response->{manifestMimeType}", $errorCb);
			}

			my $manifest = eval { decode_json(decode_base64($response->{manifest})) };
			return _gotTrackError($@, $errorCb) if $@;

			my $streamUrl = $manifest->{urls}[0];
			my ($format) = $manifest->{mimeType} =~ m|audio/(\w+)|;
			$format =~ s/flac/flc/;

			# TODO - store album gain information

			# this should not happen
			if ($format ne Plugins::TIDAL::API::getFormat) {
				$log->warn("did not get the expected format for $trackId ($format <> " . Plugins::TIDAL::API::getFormat() . ')');
				$song->pluginData(format => $format);
			}

			# main::INFOLOG && $log->info("got $format track at $streamUrl");
			$song->streamUrl($streamUrl);

			# now try to acquire the header for seeking and various details
			Slim::Utils::Scanner::Remote::parseRemoteHeader(
				$song->track, $streamUrl, $format,
				sub {
					# update what we got from parsing actual stream and update metadata
					$song->pluginData('bitrate', sprintf("%.0f" . Slim::Utils::Strings::string('KBPS'), $song->track->bitrate/1000));
					$client->currentPlaylistUpdateTime( Time::HiRes::time() );
					Slim::Control::Request::notifyFromArray( $client, [ 'newmetadata' ] );
					$successCb->();
				},
				sub {
					my ($self, $error) = @_;
					$log->warn( "could not find $format header $error" );
					$successCb->();
				}
			);
		}
	);

	main::DEBUGLOG && $log->is_debug && $log->debug("Getting next track playback info for $url");
}

my @pendingMeta = ();

sub getMetadataFor {
	my ( $class, $client, $url ) = @_;
	return {} unless $url;

	my $trackId = getId($url);
	my $meta = $cache->get( 'tidal_meta_' . ($trackId || '') );

	# if metadata is in cache, we just need to add bitrate
	if (ref $meta) {
		$meta->{metadata} = Plugins::TIDAL::API->trackMetadata($meta);

		# TODO - remove if we decide to move to our own cache file which we can version
		$meta->{artist} = $meta->{artist}->{name} if ref $meta->{artist};

		my $song = $client->playingSong() if $client;
		if ($song && ($song->track->url eq $url || $song->currentTrack->url eq $url)) {
			$meta->{bitrate} = $song->pluginData('bitrate') || 'n/a';
			# the source format: a transcoding client (e.g. Material on LMS 9.2) needs it to show the transcoded stream's rate
			$meta->{type} ||= $class->formatOverride($song);
		}
		return $meta;
	}

	my $now = time();

	# first cleanup old requests in case some got lost
	@pendingMeta = grep { $_->{time} + 60 > $now } @pendingMeta;

	# only proceed if our request is not pending and we have less than 10 in parallel
	if ( !(grep { $_->{id} == $trackId } @pendingMeta) && scalar(@pendingMeta) < 10 ) {

		push @pendingMeta, {
			id => $trackId,
			time => $now,
		};

		main::DEBUGLOG && $log->is_debug && $log->debug("adding metadata query for $trackId");

		Plugins::TIDAL::Plugin::getAPIHandler($client)->track(sub {
			my $meta = shift;
			@pendingMeta = grep { $_->{id} != $trackId } @pendingMeta;
			return unless $meta;

			main::DEBUGLOG && $log->is_debug && $log->debug("found metadata for $trackId", Data::Dump::dump($meta));
			return if @pendingMeta;

			# Update the playlist time so the web will refresh, etc
			$client->currentPlaylistUpdateTime( Time::HiRes::time() );
			Slim::Control::Request::notifyFromArray( $client, [ 'newmetadata' ] );
		}, $trackId );
	}

	my $icon = $class->getIcon();

	return $meta || {
		bitrate   => 'N/A',
		type      => Plugins::TIDAL::API::getFormat(),
		icon      => $icon,
		cover     => $icon,
	};
}

sub getIcon {
	my ( $class, $url ) = @_;
	return Plugins::TIDAL::Plugin->_pluginDataFor('icon');
}

sub getId {
	my ($id) = $_[0] =~ m{(?:tidal|wimp)://(\d+)};
	return $id;
}

1;
