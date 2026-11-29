#!/usr/bin/perl
use strict;
use warnings;

use File::Spec;
use File::Temp qw(tempdir);
use FindBin;
use Errno ();
use MIME::Base64 qw(encode_base64);
use Symbol qw(gensym);
use Test::More;
use Time::HiRes ();

our $temp = tempdir(CLEANUP => 1);
our $response;
our $cd_response;
our @requested_qualities;
our @members;
our $perl_available = 1;
our $converter_path;
our $quality = 'HI_RES_LOSSLESS';
our $track_metadata = { duration => 137 };
our @warnings;

BEGIN {
	sub main::INFOLOG () { 0 }
	sub main::DEBUGLOG () { 0 }
	$INC{$_} = __FILE__ for qw(
		Async/Util.pm JSON/XS.pm Slim/Utils/Cache.pm Slim/Utils/Log.pm
		Slim/Utils/Misc.pm Slim/Utils/Prefs.pm Slim/Utils/Timers.pm
		Slim/Player/Protocols/HTTPS.pm Plugins/TIDAL/Plugin.pm Plugins/TIDAL/API.pm
	);
}

{
	package Async::Util;
	sub achain {
		my %args = @_;
		my $index = 0;
		my $next;
		$next = sub {
			my ($result) = @_;
			if ($index < @{$args{steps}}) {
				$args{steps}[$index++]->($result, $next);
			}
			else {
				$args{cb}->($result);
			}
		};
		$next->(undef);
	}

	package JSON::XS;
	sub import {
		no strict 'refs';
		*{caller() . '::decode_json'} = sub {
			return { urls => ['https://fixture/direct.flac'], mimeType => 'audio/flac' };
		};
	}

	package Slim::Utils::Prefs;
	sub import {
		no strict 'refs';
		*{caller() . '::preferences'} = sub { bless {}, 'TestPrefs' };
	}
	package TestPrefs;
	sub get { $_[1] eq 'dashConverter' ? $main::converter_path : $main::quality }

	package Slim::Utils::Log;
	sub import {
		no strict 'refs';
		*{caller() . '::logger'} = sub { bless {}, 'TestLog' };
	}
	package TestLog;
	sub warn { shift; push @main::warnings, join '', @_ }

	package Slim::Utils::Cache;
	sub new { bless {}, shift }
	sub get { $main::track_metadata }

	package Slim::Utils::Misc;
	sub findbin { $_[0] eq 'perl' && $main::perl_available }
	sub getTempDir { $main::temp }
	sub fileURLFromPath { "file://$_[0]" }

	package Slim::Player::Protocols::HTTPS;
	sub new { bless {}, shift }
	sub getSeekData { return { sourceStreamOffset => 42, timeOffset => $_[3] } }

	package Slim::Player::ProtocolHandlers;
	sub registerURLHandler {}

	package Slim::Control::Request;
	sub notifyFromArray {}

	package Slim::Utils::Scanner::Remote;
	sub parseRemoteHeader { $_[3]->() }

	package Slim::Utils::Strings;
	sub string { 'kbps' }

	package Plugins::TIDAL::Plugin;
	sub getAPIHandler { bless {}, 'TestAPI' }
	package Plugins::TIDAL::API;
	sub getFormat { 'flc' }
	package TestAPI;
	sub getTrackUrl {
		my ($self, $cb, $id, $params) = @_;
		push @main::requested_qualities, $params->{audioquality};
		$cb->($params->{audioquality} eq 'LOSSLESS' && $main::cd_response
			? $main::cd_response : $main::response);
	}

	package TestClient;
	sub currentPlaylistUpdateTime {}
	sub syncGroupActiveMembers { @main::members ? @main::members : $_[0] }
	sub formats { @{$_[0]{formats} || ['flc']} }
	sub maxSupportedSamplerate { $_[0]{max_rate} || 0 }
	sub model { $_[0]{model} || 'streamdirect' }

	package TestTrack;
	sub url { 'tidal://123.flc' }
	sub channels {}
	sub samplerate { $_[0]{samplerate} = $_[1] if @_ > 1; $_[0]{samplerate} // 44100 }
	sub samplesize { $_[0]{samplesize} = $_[1] if @_ > 1; $_[0]{samplesize} // 16 }
	sub bitrate { 1000000 }

	package TestSong;
	our @ISA = ('Slim::Player::Song');
	sub new { bless { track => bless({}, 'TestTrack'), client => bless({}, 'TestClient') }, shift }
	sub master { $_[0]{client} }
	sub track { $_[0]{track} }
	sub duration { $_[0]{duration} = $_[1] if @_ > 1; $_[0]{duration} }
	sub streamUrl { $_[0]{streamUrl} = $_[1] if @_ > 1; $_[0]{streamUrl} }
	sub _currentTrackHandler { $_[0]{handler} = $_[1] if @_ > 1; $_[0]{handler} }
	sub currentTrackHandler { $_[0]{handler} || 'Plugins::TIDAL::ProtocolHandler' }
	sub pluginData {
		my ($self, $key, $value) = @_;
		$self->{data}{$key} = $value if @_ > 2;
		return $self->{data}{$key};
	}

	package Slim::Player::Song;
	sub handleSampleAndBitrate { return { prior => 1 } }

	package TestManifestHandle;
	use overload '""' => sub { tied(*{$_[0]})->{path} }, fallback => 1;

	package TestManifestIO;
	sub TIEHANDLE {
		my ($class, $path, $failure) = @_;
		open my $fh, '>', $path or die "Cannot create test manifest: $!";
		return bless { fh => $fh, path => $path, failure => $failure }, $class;
	}
	sub BINMODE {
		my $self = shift;
		if ($self->{failure} eq 'binmode') { $! = Errno::ENOSPC(); return 0 }
		return binmode $self->{fh};
	}
	sub PRINT {
		my $self = shift;
		if ($self->{failure} eq 'write') { $! = Errno::ENOSPC(); return 0 }
		return print {$self->{fh}} @_;
	}
	sub CLOSE {
		my $self = shift;
		my $closed = close $self->{fh};
		if ($self->{failure} eq 'close') { $! = Errno::ENOSPC(); return 0 }
		return $closed;
	}
}

my $root = File::Spec->catdir($FindBin::Bin, '..');
$converter_path = File::Spec->catfile($root, 'Bin', 'mpd-to-flac');
require File::Spec->catfile($root, 'DASH.pm');
$INC{'Plugins/TIDAL/DASH.pm'} = __FILE__;
require File::Spec->catfile($root, 'ProtocolHandler.pm');
my $squeezedsp_hook = $ENV{SQUEEZEDSP_NOWPLAYING};
if ($squeezedsp_hook && -f $squeezedsp_hook) {
	require $squeezedsp_hook;
	Plugins::SqueezeDSP::NowPlaying::install();
}

my $xml = '<MPD><SegmentTemplate timescale="10">'
	. '<SegmentTimeline><S d="600" r="1"/><S d="200"/></SegmentTimeline>'
	. '</SegmentTemplate></MPD>';
$response = {
	manifestMimeType => 'application/dash+xml',
	manifest => encode_base64($xml, ''),
	sampleRate => 44100,
	bitDepth => 24,
};
my $song = TestSong->new;
my ($success, $error);
{
	my $new = \&File::Temp::new;
	no warnings 'redefine';
	local *File::Temp::new = sub {
		my $class = shift;
		my %args;
		{ no warnings 'misc'; %args = @_ }
		return $new->($class, map { exists $args{$_} ? ($_ => $args{$_}) : () }
			qw(TEMPLATE DIR SUFFIX UNLINK));
	};
	Plugins::TIDAL::ProtocolHandler->getNextTrack($song, sub { $success++ }, sub { $error = shift });
}
ok($success && !$error, 'DASH track prepares successfully');
my $manifest_url = $song->streamUrl;
like($manifest_url, qr{^file://.*/tidal-[A-Za-z0-9_]{8}\.mpd$}, 'prepared DASH URL names the TIDAL manifest');
(my $manifest_path = $manifest_url) =~ s{^file://}{};
open my $prepared_manifest, '<', $manifest_path or die "Cannot open prepared manifest $manifest_path: $!";
is(do { local $/; <$prepared_manifest> }, $xml, 'prepared DASH manifest persists with its original contents');
close $prepared_manifest;
is($song->duration, 137, 'DASH song receives the cached track duration');
is($song->_currentTrackHandler, 'Plugins::TIDAL::DASHProtocolHandler', 'only DASH uses the seekable transcoder handler');
is(Plugins::TIDAL::DASHProtocolHandler->formatOverride($song), 'mpd',
	'normal players retain the standard DASH input');
for my $model (qw(squeezebox2 boom transporter receiver)) {
	local @members = (bless { model => $model }, 'TestClient');
	is(Plugins::TIDAL::DASHProtocolHandler->formatOverride($song), 'mpt',
		"$model selects the legacy DASH input");
}
{
	local @members = (bless({ model => 'streamdirect' }, 'TestClient'), bless({ model => 'boom' }, 'TestClient'));
	is(Plugins::TIDAL::DASHProtocolHandler->formatOverride($song), 'mpt',
		'a legacy sync member selects the legacy DASH input');
}
my $transcoder = {
	profile => 'mpd-flc-*-*',
	command => '[perl] "${plugin.tidal.dashConverter}$" $PATH$',
	sampleRate => 192000, sampleSize => 24, samplerateLimit => 48000,
	usedCapabilities => [],
};
is_deeply($song->handleSampleAndBitrate($transcoder),
	{ bitrate => undef, sampleRate => 192000, sampleSize => 24 },
	'unresampled DASH reports its actual 192 kHz output rather than LMS’s 48 kHz default');
$transcoder->{usedCapabilities} = ['D'];
is_deeply($song->handleSampleAndBitrate($transcoder),
	{ bitrate => undef, sampleRate => 48000, sampleSize => 24 },
	'downsampled DASH reports the LMS-selected output rate');
is_deeply($song->handleSampleAndBitrate({ %$transcoder, profile => 'mpt-flc-*-*' }),
	{ bitrate => undef, sampleRate => 48000, sampleSize => 24 },
	'legacy DASH retains the LMS-selected output rate');
is_deeply($song->handleSampleAndBitrate({ %$transcoder, profile => 'flc-flc-*-*' }),
	{ prior => 1 }, 'other conversion profiles are passed to the existing LMS hook');
{
	my $previous = Slim::Player::Song->can('handleSampleAndBitrate');
	my $dsp = sub {
		return { dsp => 1 } if ($_[1]{profile} || '') eq 'dsp-profile';
		return $previous->(@_);
	};
	no warnings 'redefine';
	*Slim::Player::Song::handleSampleAndBitrate = $dsp;
	Plugins::TIDAL::ProtocolHandler::_installDashSampleInfo();
	my $top = Slim::Player::Song->can('handleSampleAndBitrate');
	isnt($top, $dsp,
		'TIDAL reinstalls when another hook takes its place');
	ok(Plugins::TIDAL::ProtocolHandler::wrapsSampleInfoHook($top, $dsp),
		'TIDAL identifies its wrapper and the hook it delegates to');
	ok(!Plugins::TIDAL::ProtocolHandler::wrapsSampleInfoHook($top, $previous),
		'TIDAL does not identify a different predecessor as its immediate hook');
	Plugins::TIDAL::ProtocolHandler::_installDashSampleInfo();
	is(Slim::Player::Song->can('handleSampleAndBitrate'), $top,
		'repeated TIDAL installation does not grow the hook chain');
	is_deeply($song->handleSampleAndBitrate({ %$transcoder, profile => 'dsp-profile' }),
		{ dsp => 1 }, 'DSP hook remains in control of DSP streams');
	is_deeply($song->handleSampleAndBitrate({ %$transcoder, profile => 'flc-flc-*-*' }),
		{ prior => 1 }, 'alternating stream preparations preserve the earlier hook');
	is_deeply($song->handleSampleAndBitrate($transcoder),
		{ bitrate => undef, sampleRate => 48000, sampleSize => 24 },
		'DSP wrapper delegates DASH output reporting to TIDAL');
}
SKIP: {
	skip 'set SQUEEZEDSP_NOWPLAYING to the SqueezeDSP NowPlaying.pm', 3
		unless $squeezedsp_hook && -f $squeezedsp_hook;
	Plugins::SqueezeDSP::NowPlaying::install();
	Plugins::TIDAL::ProtocolHandler::_installDashSampleInfo();
	my $top = Slim::Player::Song->can('handleSampleAndBitrate');
	Plugins::SqueezeDSP::NowPlaying::install();
	Plugins::TIDAL::ProtocolHandler::_installDashSampleInfo();
	is_deeply($song->handleSampleAndBitrate({ %$transcoder, profile => 'flc-flc-*-*' }),
		{ prior => 1 }, 'real SqueezeDSP and TIDAL reinstalls preserve the earliest hook');
	is_deeply($song->handleSampleAndBitrate($transcoder),
		{ bitrate => undef, sampleRate => 48000, sampleSize => 24 },
		'real interleaved hooks retain DASH output reporting');
	is(Slim::Player::Song->can('handleSampleAndBitrate'), $top,
		'continued playback does not grow the hook chain');
}
my $handler = $song->_currentTrackHandler;
ok($handler->canTranscodeSeek, 'DASH handler requests transcoder seeking');
is_deeply($handler->getSeekData(undef, $song, 73), { timeOffset => 60 }, 'forward seek uses the preceding segment boundary');
is_deeply($handler->getSeekData(undef, $song, 29), { timeOffset => 0 }, 'backward seek can return to the first segment');
is_deeply($handler->getSeekData(undef, $song, 120), { timeOffset => 120 }, 'exact boundary selects the next segment');
ok(!defined $handler->getSeekData(undef, $song, 140), 'seek beyond available segments is rejected');

my $fractional = Plugins::TIDAL::DASH::timeline(
	'<MPD><SegmentTemplate timescale="3"><SegmentTimeline><S d="1" r="2"/></SegmentTimeline></SegmentTemplate></MPD>'
);
my ($index, $boundary) = Plugins::TIDAL::DASH::segment_at($fractional, 0.5);
is($index, 1, 'fractional seek selects its containing segment');
is((Plugins::TIDAL::DASH::segment_at($fractional, $boundary))[0], 1,
	'a fractional boundary survives a second seek lookup');

$track_metadata = undef;
my $uncached_song = TestSong->new;
($success, $error) = (0, undef);
Plugins::TIDAL::ProtocolHandler->getNextTrack($uncached_song, sub { $success++ }, sub { $error = shift });
ok($success && !$error, 'DASH track without cached metadata prepares');
is($uncached_song->duration, 140, 'segment timeline supplies a duration when metadata is missing');

my $known_song = TestSong->new;
$known_song->duration(135);
($success, $error) = (0, undef);
Plugins::TIDAL::ProtocolHandler->getNextTrack($known_song, sub { $success++ }, sub { $error = shift });
ok($success && !$error, 'DASH track with an existing duration prepares');
is($known_song->duration, 135, 'existing song duration is preserved');

$response = {
	manifestMimeType => 'application/vnd.tidal.bt',
	manifest => encode_base64('{}', ''),
};
my $cd_song = TestSong->new;
($success, $error) = (0, undef);
Plugins::TIDAL::ProtocolHandler->getNextTrack($cd_song, sub { $success++ }, sub { $error = shift });
ok($success && !$error, 'direct FLAC track prepares successfully');
ok(!defined $cd_song->_currentTrackHandler, 'direct FLAC keeps the normal handler');
{
	local @members = (bless { model => 'boom' }, 'TestClient');
	is(Plugins::TIDAL::ProtocolHandler->formatOverride($cd_song), 'flc',
		'legacy direct FLAC retains its original format');
	ok(Plugins::TIDAL::ProtocolHandler->forceTranscode($members[0], 'flc'),
		'legacy direct FLAC retains the existing transcoding precaution');
}
is_deeply(Plugins::TIDAL::ProtocolHandler->getSeekData(undef, $cd_song, 42),
	{ sourceStreamOffset => 42, timeOffset => 42 }, 'direct FLAC keeps inherited HTTP seeking');

{
	local $quality = 'LOSSLESS';
	local $perl_available = 0;
	@requested_qualities = ();
	my $original_cd_song = TestSong->new;
	($success, $error) = (0, undef);
	Plugins::TIDAL::ProtocolHandler->getNextTrack($original_cd_song, sub { $success++ }, sub { $error = shift });
	ok($success && !$error, 'CD quality plays a direct FLAC without the DASH converter');
	is_deeply(\@requested_qualities, ['LOSSLESS'], 'CD quality requests the original LOSSLESS profile');
	is($original_cd_song->streamUrl, 'https://fixture/direct.flac', 'CD quality retains the direct FLAC URL');
	ok(!defined $original_cd_song->_currentTrackHandler, 'CD quality retains the original HTTP handler');
	is_deeply(Plugins::TIDAL::ProtocolHandler->getSeekData(undef, $original_cd_song, 42),
		{ sourceStreamOffset => 42, timeOffset => 42 }, 'CD quality retains original HTTP seeking');
}

$cd_response = $response;
$response = {
	manifestMimeType => 'application/dash+xml',
	manifest => encode_base64($xml, ''),
	sampleRate => 192000,
	bitDepth => 24,
};
for my $case (
	[ 'CD-rate player', [{ formats => ['flc'], max_rate => 44100 }] ],
	[ 'PCM player below the source rate', [{ formats => ['pcm', 'mp3'], max_rate => 48000 }] ],
	[ 'MP3-only player', [{ formats => ['mp3'], max_rate => 48000 }] ],
	[ 'CD-rate sync member', [
		{ formats => ['flc'], max_rate => 192000 }, { formats => ['flc'], max_rate => 44100 },
	] ],
	[ 'sync group without a common lossless format', [
		{ formats => ['flc', 'mp3'], max_rate => 192000 },
		{ formats => ['pcm', 'mp3'], max_rate => 192000 },
	] ],
) {
	@members = map { bless $_, 'TestClient' } @{$case->[1]};
	@requested_qualities = ();
	my $limited_song = TestSong->new;
	($success, $error) = (0, undef);
	Plugins::TIDAL::ProtocolHandler->getNextTrack($limited_song, sub { $success++ }, sub { $error = shift });
	ok($success && !$error, "$case->[0] prepares the CD stream");
	is_deeply(\@requested_qualities, ['HI_RES_LOSSLESS', 'LOSSLESS'], "$case->[0] requests CD fallback");
	ok(!defined $limited_song->_currentTrackHandler, "$case->[0] keeps the direct FLAC handler");
}
@members = (bless { formats => ['mp3'], max_rate => 48000 }, 'TestClient');
my $bad_direct_song = TestSong->new;
$bad_direct_song->track->samplesize(24);
($success, $error) = (0, undef);
Plugins::TIDAL::ProtocolHandler->getNextTrack($bad_direct_song, sub { $success++ }, sub { $error = shift });
like($error, qr/cannot be sent losslessly/, 'unsafe direct FLAC fallback is rejected after header parsing');
ok(!$success, 'unsafe direct FLAC fallback does not report success');
@members = (bless { formats => ['flc'], max_rate => 192000 }, 'TestClient');
@requested_qualities = ();
my $capable_song = TestSong->new;
($success, $error) = (0, undef);
Plugins::TIDAL::ProtocolHandler->getNextTrack($capable_song, sub { $success++ }, sub { $error = shift });
ok($success && !$error, 'capable player prepares the Hi-Res stream');
is_deeply(\@requested_qualities, ['HI_RES_LOSSLESS'], 'capable player does not request CD fallback');
is($capable_song->_currentTrackHandler, 'Plugins::TIDAL::DASHProtocolHandler', 'capable player keeps the DASH handler');

for my $rate (48000, 192000) {
	local $response = { %$response, sampleRate => $rate };
	@members = (bless { formats => ['flc'], max_rate => 48000 }, 'TestClient');
	@requested_qualities = ();
	($success, $error) = (0, undef);
	Plugins::TIDAL::ProtocolHandler->getNextTrack(TestSong->new, sub { $success++ }, sub { $error = shift });
	ok($success && !$error, "$rate Hz Hi-Res prepares for a 48 kHz FLAC player");
	is_deeply(\@requested_qualities, ['HI_RES_LOSSLESS'],
		"$rate Hz Hi-Res is left to LMS rather than requesting CD");
}
{
	local $response = { %$response, sampleRate => 48000 };
	@members = (bless { formats => ['pcm'], max_rate => 48000 }, 'TestClient');
	@requested_qualities = ();
	($success, $error) = (0, undef);
	Plugins::TIDAL::ProtocolHandler->getNextTrack(TestSong->new, sub { $success++ }, sub { $error = shift });
	ok($success && !$error, '48 kHz/24-bit DASH prepares for a 48 kHz PCM player');
	is_deeply(\@requested_qualities, ['HI_RES_LOSSLESS'],
		'PCM player does not request CD when the source rate is supported');
}

$perl_available = 0;
@requested_qualities = ();
my $no_converter_song = TestSong->new;
($success, $error) = (0, undef);
Plugins::TIDAL::ProtocolHandler->getNextTrack($no_converter_song, sub { $success++ }, sub { $error = shift });
ok($success && !$error, 'missing Perl interpreter prepares the CD stream');
is_deeply(\@requested_qualities, ['HI_RES_LOSSLESS', 'LOSSLESS'], 'missing converter requests CD fallback');
$perl_available = 1;
my $saved_converter_path = $converter_path;
$converter_path = File::Spec->catfile($temp, 'missing-converter');
@requested_qualities = ();
my $missing_script_song = TestSong->new;
($success, $error) = (0, undef);
Plugins::TIDAL::ProtocolHandler->getNextTrack($missing_script_song, sub { $success++ }, sub { $error = shift });
ok($success && !$error, 'missing converter script prepares the CD stream');
is_deeply(\@requested_qualities, ['HI_RES_LOSSLESS', 'LOSSLESS'], 'missing script requests CD fallback');
$converter_path = $saved_converter_path;

$cd_response = {
	manifestMimeType => 'application/dash+xml',
	manifest => encode_base64($xml, ''),
	sampleRate => 44100,
	bitDepth => 16,
};
for my $formats (['pcm', 'aif', 'mp3'], ['mp3']) {
	@members = (bless { formats => $formats, max_rate => 48000 }, 'TestClient');
	@requested_qualities = ();
	my $legacy_song = TestSong->new;
	($success, $error) = (0, undef);
	Plugins::TIDAL::ProtocolHandler->getNextTrack($legacy_song, sub { $success++ }, sub { $error = shift });
	ok($success && !$error, "CD DASH prepares for a player supporting @$formats");
	is_deeply(\@requested_qualities, ['HI_RES_LOSSLESS', 'LOSSLESS'], 'CD DASH is requested after Hi-Res');
	is($legacy_song->_currentTrackHandler, 'Plugins::TIDAL::DASHProtocolHandler', 'CD DASH uses the DASH handler');
}
$quality = 'LOSSLESS';
@requested_qualities = ();
($success, $error) = (0, undef);
Plugins::TIDAL::ProtocolHandler->getNextTrack(TestSong->new, sub { $success++ }, sub { $error = shift });
ok($success && !$error, 'CD DASH also prepares when LOSSLESS is selected directly');
is_deeply(\@requested_qualities, ['LOSSLESS'], 'direct CD request is not retried');

$perl_available = 0;
($success, $error) = (0, undef);
Plugins::TIDAL::ProtocolHandler->getNextTrack(TestSong->new, sub { $success++ }, sub { $error = shift });
like($error, qr/requires .* converter/, 'CD DASH reports a missing converter');
ok(!$success, 'missing CD DASH converter does not report success');
$perl_available = 1;

for my $case (
	[ { %$cd_response, bitDepth => 24 }, qr/cannot be sent losslessly/, 'unsafe bit depth' ],
	[ { %$cd_response, sampleRate => 96000 }, qr/sample rate/, 'unsupported sample rate' ],
	[ { %$cd_response, bitDepth => undef }, qr/missing/, 'missing audio metadata' ],
) {
	local $cd_response = $case->[0];
	($success, $error) = (0, undef);
	Plugins::TIDAL::ProtocolHandler->getNextTrack(TestSong->new, sub { $success++ }, sub { $error = shift });
	like($error, $case->[1], "$case->[2] is reported");
	ok(!$success, "$case->[2] does not report success");
}
$quality = 'HI_RES_LOSSLESS';
@members = ();

for my $failure (qw(create binmode write close)) {
	my $path = File::Spec->catfile($temp, "failed-$failure.mpd");
	local @warnings;
	no warnings 'redefine';
	local *File::Temp::new = sub {
		die "simulated creation failure\n" if $failure eq 'create';
		my $fh = gensym();
		tie *$fh, 'TestManifestIO', $path, $failure;
		return bless $fh, 'TestManifestHandle';
	};
	($success, $error) = (0, undef);
	Plugins::TIDAL::ProtocolHandler->getNextTrack(TestSong->new, sub { $success++ }, sub { $error = shift });
	ok(!$success, "$failure failure does not report successful playback preparation");
	like($error, qr/Could not save DASH manifest/, "$failure failure reaches the error callback");
	like(join(' ', @warnings), qr/Cannot (?:create|set|write|close) DASH manifest/,
		"$failure failure is logged");
	ok(!-e $path, "$failure failure leaves no partial manifest");
}

my $other = File::Spec->catfile($temp, 'other-service.mpd');
my $old_tidal = File::Spec->catfile($temp, 'tidal-abcdefgh.mpd');
for my $path ($other, $old_tidal) {
	open my $fh, '>', $path or die "Cannot create $path: $!";
	close $fh or die "Cannot close $path: $!";
	utime(time - 7201, time - 7201, $path) or die "Cannot age $path: $!";
}
Plugins::TIDAL::ProtocolHandler::_writeDashManifest($xml);
ok(-f $other, "cleanup preserves another service's old manifest");
ok(!-e $old_tidal, 'cleanup removes an expired TIDAL manifest');
my $owner = TestSong->new;
my $owned_url = Plugins::TIDAL::ProtocolHandler::_writeDashManifest($xml, $owner);
(my $owned_path = $owned_url) =~ s{^file://}{};
utime(time - 7201, time - 7201, $owned_path) or die "Cannot age $owned_path: $!";
Plugins::TIDAL::ProtocolHandler::_writeDashManifest($xml);
ok(-f $owned_path, 'cleanup retains an old manifest while its song is alive');
undef $owner;
Plugins::TIDAL::ProtocolHandler::_writeDashManifest($xml);
ok(!-e $owned_path, 'cleanup removes the old manifest after its song is released');

done_testing();
