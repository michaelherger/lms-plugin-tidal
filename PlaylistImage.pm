package Plugins::TIDAL::PlaylistImage;

# A playlist's picture under a URL that stays valid.
#
# TIDAL replaces the picture of its editorial playlists from time to time
# and deletes the old image. A favorite or a pinned item keeps the image
# URL it was created with, and ends up with a broken picture. Playlists
# therefore get /plugins/TIDAL/playlistimage/<uuid>/image.jpg as their
# image: it redirects to the image proxy URL of the playlist's current
# picture.
#
# Favorites and pins are often the only place a playlist is seen, so a
# picture older than an hour is checked with TIDAL when it is asked for.
# If TIDAL does not answer, the last known picture is used, and without
# one the default playlist icon: never a broken image.
#
# The leading slash matters: in app lists Material uses an icon that
# starts with neither "/" nor "http" as it is, relative to its own page
# (/material/plugins/...).

use strict;

use HTTP::Status qw(RC_MOVED_TEMPORARILY RC_NOT_FOUND);
use URI::Escape qw(uri_escape_utf8);

use Slim::Utils::Cache;
use Slim::Utils::Log;

use constant PATH => 'plugins/TIDAL/playlistimage/';

# how long the browser may reuse a redirect, when to check a picture with
# TIDAL again, and how long to keep the last known one
use constant REDIRECT_TTL => 3600;
use constant REFRESH_AFTER => 3600;
use constant IMAGE_TTL => 86400 * 30;

use constant FALLBACK_IMAGE => '/html/images/playlists.png';
use constant FALLBACK_TTL => 300;

my $log = logger('plugin.tidal');
my $cache = Slim::Utils::Cache->new;

sub init {
	Slim::Web::Pages->addRawFunction(qr{^/\Q${\PATH}\E}, \&_handleRequest);
}

# The stable image URL for a playlist, remembering its current picture.
sub url {
	my ($class, $playlist, $currentImage) = @_;

	my $uuid = $playlist->{uuid};
	return $currentImage unless $uuid && $currentImage && $currentImage =~ /^https?:/;

	_remember($uuid, $currentImage);

	return '/' . PATH . "$uuid/image.jpg";
}

sub _handleRequest {
	my ($httpClient, $response) = @_;

	my ($uuid, $file) = $response->request->uri->path =~ m{\Q${\PATH}\E([0-9a-f-]+)/([^/]+)$}i;
	return _notFound($httpClient, $response) unless $uuid && $file;

	_currentImage($uuid, sub {
		my $image = shift;

		if ($image) {
			# keep the resizing spec (image_300x300_f.jpg) for the image proxy
			_redirect($httpClient, $response, '/imageproxy/' . uri_escape_utf8($image) . "/$file", REDIRECT_TTL);
		}
		else {
			_redirect($httpClient, $response, FALLBACK_IMAGE, FALLBACK_TTL);
		}
	});
}

sub _currentImage {
	my ($uuid, $cb) = @_;

	my $known = $cache->get(_cacheKey($uuid));
	return $cb->($known->{image}) if $known && time() - $known->{time} < REFRESH_AFTER;

	# without an account we can't ask TIDAL
	return $cb->($known && $known->{image}) unless Plugins::TIDAL::API->getSomeUserId();

	Plugins::TIDAL::Plugin::getAPIHandler()->playlistData(sub {
		my $playlist = shift;
		my $image = $playlist && $playlist->{uuid} && Plugins::TIDAL::API->getImageUrl($playlist);

		if ($image && $image =~ /^https?:/) {
			_remember($uuid, $image);
			return $cb->($image);
		}

		$log->warn("No picture from TIDAL for playlist $uuid" . ($known ? ', using the last known one' : ''));
		$cb->($known && $known->{image});
	}, $uuid);
}

sub _remember {
	my ($uuid, $image) = @_;
	$cache->set(_cacheKey($uuid), { image => $image, time => time() }, IMAGE_TTL);
}

sub _redirect {
	my ($httpClient, $response, $location, $ttl) = @_;

	$response->code(RC_MOVED_TEMPORARILY);
	$response->header('Location' => $location);
	$response->header('Cache-Control' => "max-age=$ttl");
	_respond($httpClient, $response, '');
}

sub _notFound {
	my ($httpClient, $response) = @_;

	$response->code(RC_NOT_FOUND);
	_respond($httpClient, $response, 'Not found');
}

sub _respond {
	my ($httpClient, $response, $body) = @_;

	$response->content_type('text/plain');
	$response->content_length(length $body);
	Slim::Web::HTTP::addHTTPResponse($httpClient, $response, \$body);
}

sub _cacheKey { 'tidal_playlist_picture_' . $_[0] }

1;
