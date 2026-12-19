package Plugins::TIDAL::Artwork;

# A favorite or pin keeps the URL it was saved with, but TIDAL replaces
# playlist pictures and deletes the old ones. An artist listed on a track
# or album may not have a picture until we ask for the artist itself.
#
# Resolve both when the image is requested. Redirect to the image proxy
# with the actual picture URL, so its long-lived cache is shared across
# menus and only gets a new entry when the picture changes.

use strict;

use HTTP::Status qw(RC_MOVED_TEMPORARILY RC_NOT_FOUND);
use URI::Escape qw(uri_escape_utf8);

use Slim::Utils::Cache;
use Slim::Utils::Log;

# how long the browser may reuse a redirect, when to check a picture with
# TIDAL again, and how long to keep the last known one
use constant REDIRECT_TTL => 3600;
use constant REFRESH_AFTER => 3600;
use constant IMAGE_TTL => 86400 * 30;

use constant FALLBACK_TTL => 300;

my $log = logger('plugin.tidal');
my $cache = Slim::Utils::Cache->new;

sub init {
	Slim::Web::Pages->addRawFunction(qr{^/plugins/TIDAL/(?:playlist|artist)image/}, \&_handleRequest);
}

# Material needs a leading slash for local images in app lists.
sub playlistUrl {
	my ($class, $playlist) = @_;

	my $currentImage = Plugins::TIDAL::API->getImageUrl($playlist);
	my $uuid = $playlist->{uuid};
	return $currentImage unless $uuid && $currentImage && $currentImage =~ /^https?:/;

	_remember($uuid, $currentImage);

	return "/plugins/TIDAL/playlistimage/$uuid/image.jpg";
}

sub artistUrl {
	my ($class, $artist) = @_;

	return "/plugins/TIDAL/artistimage/$artist->{id}/image.jpg" if $artist->{id} && !$artist->{picture};

	return Plugins::TIDAL::API->getImageUrl({ picture => $artist->{picture} }, 'usePlaceholder', 'artist');
}

sub _handleRequest {
	my ($httpClient, $response) = @_;

	my ($uuid, $artistId, $file) = $response->request->uri->path =~ m{
		^/plugins/TIDAL/
		(?: playlistimage/([0-9a-f-]+) | artistimage/(\d+) )
		/([^/]+)$
	}ix;

	# there is never a body, and keep-alive connections need to know
	$response->content_length(0);

	if (!$uuid && !$artistId) {
		$response->code(RC_NOT_FOUND);
		return Slim::Web::HTTP::addHTTPResponse($httpClient, $response, \'');
	}

	my $redirect = sub {
		my $image = shift;

		# keep the resizing spec (image_300x300_f.jpg) for the image proxy
		my $location = $image
			? '/imageproxy/' . uri_escape_utf8($image) . "/$file"
			: $uuid ? '/html/images/playlists.png' : '/' . Plugins::TIDAL::Plugin->_pluginDataFor('icon');
		my $ttl = $image ? REDIRECT_TTL : FALLBACK_TTL;

		$response->code(RC_MOVED_TEMPORARILY);
		$response->header('Location' => $location);
		$response->header('Cache-Control' => "max-age=$ttl");
		Slim::Web::HTTP::addHTTPResponse($httpClient, $response, \'');
	};

	return _playlistImage($uuid, $redirect) if $uuid;
	_artistImage($artistId, $redirect);
}

sub _artistImage {
	my ($id, $cb) = @_;

	return $cb->() unless Plugins::TIDAL::API->getSomeUserId();

	Plugins::TIDAL::Plugin::getAPIHandler()->getArtist(sub {
		my $artist = shift;
		$cb->($artist->{id} && Plugins::TIDAL::API->getImageUrl($artist, undef, 'artist'));
	}, $id);
}

sub _playlistImage {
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

sub _cacheKey { 'tidal_playlist_picture_' . $_[0] }

1;
