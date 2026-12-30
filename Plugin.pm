package Plugins::TIDAL::Plugin;

use strict;
use Async::Util;
use List::Util qw(first);
use Tie::Cache::LRU;
use URI::Escape qw(uri_escape_utf8);

use base qw(Slim::Plugin::OPMLBased);

use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(cstring);

use Plugins::TIDAL::API::Async;
use Plugins::TIDAL::API::Auth;
use Plugins::TIDAL::PlaylistImage;
use Plugins::TIDAL::ProtocolHandler;

use constant MODULE_MATCH_REGEX => qr/MIX_LIST|MIXED_TYPES_LIST|PLAYLIST_LIST|ALBUM_LIST|TRACK_LIST|HORIZONTAL_LIST/;
use constant MAX_RECENT_SEARCHES => 30;

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.tidal',
	description  => 'PLUGIN_TIDAL_NAME',
	defaultLevel => 'WARN',
});

my $prefs = preferences('plugin.tidal');

# pages opened by their link, see _openLink()
tie my %openedPages, 'Tie::Cache::LRU', 64;

$prefs->migrate(3, sub {
	$prefs->remove('accounts', 'cid', 'sec');
	1;
});

$prefs->migrate(2, sub {
	$prefs->set('quality', 'LOSSLESS') if $prefs->get('quality') eq 'HI_RES';
	1;
});

sub initPlugin {
	my $class = shift;

	$prefs->init({
		quality => 'HIGH',
		preferExplicit => 0,
		countryCode => '',
		favoritesOrder => '',
	});

	# reset the API ref when a player changes user
	$prefs->setChange( sub {
		my ($pref, $userId, $client) = @_;
		$client->pluginData(api => 0);
	}, 'userId');

	$prefs->setValidate({ 'validator' => sub {
		my $new = $_[1];
		# countryCode must be empty or a 2-letter country code
		return !defined $new || $new eq '' || $new =~ /^[A-Z]{2}$/i;
	} }, 'countryCode');

	Plugins::TIDAL::API::Auth->init();

	if (main::WEBUI) {
		require Plugins::TIDAL::Settings;
		require Plugins::TIDAL::Settings::Auth;
		require Plugins::TIDAL::InfoMenu;
		Plugins::TIDAL::Settings->new();
		Plugins::TIDAL::Settings::Auth->new();
		Plugins::TIDAL::InfoMenu->init();
	}

	Plugins::TIDAL::PlaylistImage->init();

	Slim::Player::ProtocolHandlers->registerHandler('tidal', 'Plugins::TIDAL::ProtocolHandler');
	# Hijack the old wimp:// URLs
	Slim::Player::ProtocolHandlers->registerHandler('wimp', 'Plugins::TIDAL::ProtocolHandler');
	Slim::Music::Import->addImporter('Plugins::TIDAL::Importer', { use => 1 });

	# Track Info item
	Slim::Menu::TrackInfo->registerInfoProvider( tidalTrackInfo => (
		func  => \&trackInfoMenu,
	) );

	Slim::Menu::ArtistInfo->registerInfoProvider( tidalArtistInfo => (
		func => \&artistInfoMenu
	) );

	Slim::Menu::AlbumInfo->registerInfoProvider( tidalAlbumInfo => (
		func => \&albumInfoMenu
	) );

	Slim::Menu::GlobalSearch->registerInfoProvider( tidalSearch => (
		func => \&searchMenu
	) );

	Slim::Control::Request::addDispatch( [ 'tidal', 'recentsearches' ], [ 1, 0, 1, \&recentSearchesCLI ] );

	$class->SUPER::initPlugin(
		feed   => \&handleFeed,
		tag    => 'tidal',
		menu   => 'apps',
		is_app => 1,
	);
}

sub postinitPlugin {
	my $class = shift;

	if ( Slim::Utils::PluginManager->isEnabled('Plugins::MaterialSkin::Plugin') && Plugins::MaterialSkin::Plugin->can('registerHomeExtra') ) {
		eval {
			require Plugins::TIDAL::HomeExtras;
		};
		$log->error("Could not load TIDAL Home Extras: $@") if $@;
	}

	if ( Slim::Utils::PluginManager->isEnabled('Slim::Plugin::OnlineLibrary::Plugin') ) {
		Slim::Plugin::OnlineLibrary::Plugin->addLibraryIconProvider('tidal', '/plugins/TIDAL/html/emblem.png');

		require Slim::Plugin::OnlineLibrary::BrowseArtist;
		Slim::Plugin::OnlineLibrary::BrowseArtist->registerBrowseArtistItem( TIDAL => sub {
			my ( $client ) = @_;

			return {
				name => cstring($client, 'BROWSE_ON_SERVICE', 'TIDAL'),
				type => 'link',
				icon => $class->_pluginDataFor('icon'),
				url  => \&browseArtistMenu,
			};
		} );
	}

	if ( Slim::Utils::PluginManager->isEnabled('Slim::Plugin::DontStopTheMusic::Plugin') ) {
		require Plugins::TIDAL::DontStopTheMusic;
		Plugins::TIDAL::DontStopTheMusic->init();
	}

	if ( Slim::Utils::PluginManager->isEnabled('Plugins::LastMix::Plugin') ) {
		eval {
			require Plugins::LastMix::Services;
		};

		if (!$@) {
			main::INFOLOG && $log->info("LastMix plugin is available - let's use it!");
			require Plugins::TIDAL::LastMix;
			Plugins::LastMix::Services->registerHandler('Plugins::TIDAL::LastMix', 'lossless');
		}
	}
}

sub onlineLibraryNeedsUpdate {
	my $class = shift;
	require Plugins::TIDAL::Importer;
	return Plugins::TIDAL::Importer->needsUpdate(@_);
}

sub getLibraryStats {
	require Plugins::TIDAL::Importer;
	my $totals = Plugins::TIDAL::Importer->getLibraryStats();
	return wantarray ? ('PLUGIN_TIDAL_NAME', $totals) : $totals;
}

sub handleFeed {
	my ($client, $cb, $args) = @_;

	if ( !Plugins::TIDAL::API->getSomeUserId() ) {
		return $cb->({
			items => [{
				name => cstring($client, 'PLUGIN_TIDAL_REQUIRES_CREDENTIALS'),
				type => 'textarea',
			}]
		});
	}

	if (my ($type, $id) = ($args->{params}->{link} || '') =~ /^tidal:(\w+):([\w-]+)$/) {
		return _openLink($client, $cb, $args, $type, $id);
	}

	if ($args->{params} && (my $menu = $args->{params}->{menu})) {
		if ($menu eq 'home_heroes_home') {
			return getHome( $client, sub {
				my $items = shift;

				$cb->($items);
			} );
		}
		elsif ($menu eq 'home_heroes_mix') {
			return getMyMixes( $client, $cb );
		}
		elsif ($menu eq 'home_heroes_moods') {
			return getMoods( $client, $cb );
		}
	}

	my $items = [{
		name => cstring($client, 'HOME'),
		image => 'plugins/TIDAL/html/home.png',
		type => 'link',
		url => \&getHome,
	},{
		name => cstring($client, 'PLUGIN_TIDAL_FEATURES'),
		image => 'plugins/TIDAL/html/featured_MTL_svg_trophy.png',
		type => 'link',
		url => \&getFeatured,
	},{
		name => cstring($client, 'PLUGIN_TIDAL_MY_MIX'),
		image => 'plugins/TIDAL/html/mix_MTL_svg_stream.png',
		type => 'link',
		url => \&getMyMixes,
	},{
		name => cstring($client, 'PLAYLISTS'),
		image => 'html/images/playlists.png',
		type => 'link',
		url => \&getCollectionPlaylists,
	},{
		name => cstring($client, 'ALBUMS'),
		image => 'html/images/albums.png',
		type => 'link',
		url => \&getFavorites,
		passthrough => [{ type => 'albums' }],
	},{
		name => cstring($client, 'SONGS'),
		image => 'html/images/playall.png',
		type => 'link',
		url => \&getFavorites,
		passthrough => [{ type => 'tracks' }],
	},{
		name => cstring($client, 'ARTISTS'),
		image => 'html/images/artists.png',
		type => 'link',
		url => \&getFavorites,
		passthrough => [{ type => 'artists' }],
	},{
		name  => cstring($client, 'SEARCH'),
		image => 'html/images/search.png',
		type  => 'link',
		url   => \&getSearches,
	},{
		name  => cstring($client, 'GENRES'),
		image => 'html/images/genres.png',
		type => 'link',
		url  => \&getGenres,
	},{
		name  => cstring($client, 'PLUGIN_TIDAL_MOODS'),
		image => 'plugins/TIDAL/html/moods_MTL_icon_celebration.png',
		type => 'link',
		url  => \&getMoods,
	} ];

	if ($client && scalar keys %{$prefs->get('accounts') || {}} > 1) {
		push @$items, {
			name => cstring($client, 'PLUGIN_TIDAL_SELECT_ACCOUNT'),
			image => __PACKAGE__->_pluginDataFor('icon'),
			url => \&selectAccount,
		};
	}

	# Search opens the recent searches, unless the request comes with a text to search for
	my $position = first { ($items->[$_]->{url} || '') eq \&getSearches } 0 .. $#$items;
	if ( _hasSearchText($args->{params}) ) {
		$items->[$position]->{type} = 'search';
		$items->[$position]->{url}  = \&newSearch;
	}
	else {
		$items->[$position]->{passthrough} = [{ position => $position }];
	}

	$cb->({ items => $items });
}

sub browseArtistMenu {
	my ($client, $cb, $params, $args) = @_;

	my $artistId = $params->{artist_id} || $args->{artist_id};
	if ( defined($artistId) && $artistId =~ /^\d+$/ && (my $artistObj = Slim::Schema->resultset("Contributor")->find($artistId))) {
		my $renderer = sub {
			my $items = shift || { items => [] };
			$items = $items->{items};

			if ($items && ref $items eq 'ARRAY' && scalar @$items > 0) {
				$items = [ grep {
					Slim::Utils::Text::ignoreCase($_->{name} ) eq $artistObj->namesearch;
				} @$items ];
			}

			if (scalar @$items == 1) {
				return getArtist($client, $cb, $params, @{$items->[0]->{passthrough}});
			}

			$cb->( {
				items => $items
			} );
		};

		if (my ($extId) = grep /tidal:artist:(\d+)/, @{$artistObj->extIds}) {
			($args->{artistId}) = $extId =~ /tidal:artist:(\d+)/;
			return getArtist($client, $cb, $params, $args);
		}
		else {
			$args->{search} = $artistObj->name;
			$args->{type} = 'artists';

			return search($client, $renderer, $params, $args);
		}
	}

	$cb->([{
		type  => 'text',
		title => cstring($client, 'EMPTY'),
	}]);
}

sub _openLink {
	my ($client, $cb, $args, $type, $id) = @_;

	my $link = "tidal:$type:$id";
	my $key  = join(':', getAPIHandler($client)->userId || '', $link);

	# Some clients add a page with a command for each of its items, all at once. If we had to ask
	# TIDAL for each, the fastest answer would come first. So use the page as it was opened.
	if (defined $args->{params}->{item_id} && (my $page = $openedPages{$key})) {
		return $cb->($page);
	}

	my $done = sub {
		# the query is for the items of this page
		my $page = $openedPages{$key} = { %{$_[0]}, query => { link => $link } };
		$cb->($page);
	};

	if ($type eq 'artist') {
		getArtist($client, $done, $args, { artistId => $id });
	}
	elsif ($type eq 'album') {
		getAlbum($client, $done, $args, { id => $id });
	}
	elsif ($type eq 'playlist') {
		# A direct link has no parent row to tell us if this is our own playlist.
		getAPIHandler($client)->playlistData(sub {
			my $playlist = shift || {};
			getPlaylist($client, $done, $args, { uuid => $id, creatorId => $playlist->{creator}->{id}, title => $playlist->{title} });
		}, $id);
	}
	elsif ($type eq 'track_mix') {
		getTrackRadio($client, $done, $args, { id => $id });
	}
	else {
		# A list has already supplied the tracks. Don't fetch each one again.
		my $track = Slim::Utils::Cache->new->get("tidal_meta_$id");
		my $render = sub {
			$done->({ items => _renderTracks([ shift || () ], { addArtistToTitle => 1 }) });
		};
		$track && $track->{title} ? $render->($track) : getAPIHandler($client)->track($render, $id);
	}
}

sub selectAccount {
	my ( $client, $cb ) = @_;

	my $userId = getAPIHandler($client)->userId;
	my $items = [ map {
		my $name = Plugins::TIDAL::API->getHumanReadableName($_);
		$name = '* ' . $name if $_->{userId} == $userId;

		{
			name => $name,
			url => sub {
				my ($client, $cb2, $params, $args) = @_;
				$prefs->client($client)->set('userId', $args->{id});

				$cb2->({ items => [{
					nextWindow => 'grandparent',
				}] });
			},
			passthrough => [{
				id => $_->{userId}
			}],
			nextWindow => 'parent'
		}
	} sort values %{ $prefs->get('accounts') || {} } ];

	$cb->({ items => $items });
}

sub albumInfoMenu {
	my ($client, $url, $album, $remoteMeta) = @_;
	$remoteMeta ||= {};

	my ($artist) = $album->artistsForRoles('ARTIST');
	($artist) = $album->artistsForRoles('ALBUMARTIST') unless $artist;

	return _objInfoMenu($client,
		$album->extid,
		($artist && $artist->name) || $remoteMeta->{artist},
		$album->title || $remoteMeta->{album},
	);
}

sub trackInfoMenu {
	my ( $client, $url, $track, $remoteMeta ) = @_;
	$remoteMeta ||= {};

	my $isTidalTrack = $url =~ /^tidal:/;
	my $extid = $track->extid;
	$extid ||= $url if $isTidalTrack;

	my $artist = $track->remote ? $remoteMeta->{artist} : $track->artistName;
	my $album  = $track->remote ? $remoteMeta->{album} : $track->albumname;
	my $title  = $track->remote ? $remoteMeta->{title} : $track->title;

	my $search = cstring($client, 'SEARCH');
	my $items = [];

	my $artists = ($track->remote && $isTidalTrack) ? $remoteMeta->{artists} : [];
	my $albumId = ($track->remote && $isTidalTrack) ? $remoteMeta->{album_id} : undef;
	my $trackId = Plugins::TIDAL::ProtocolHandler::getId($track->url);

	push @$items, {
		name => $album,
		line1 => $album,
		line2 => $artist,
		favorites_url => 'tidal://album:' . $albumId,
		type => 'playlist',
		url => \&getAlbum,
		image => Plugins::TIDAL::API->getImageUrl($remoteMeta, 'usePlaceholder'),
		passthrough => [{ id => $albumId }],
	} if $albumId;

	foreach my $_artist (@$artists) {
		push @$items, _renderArtist($client, $_artist);
	}

	push @$items, {
		name => cstring($client, 'PLUGIN_TIDAL_TRACK_MIX'),
		type => 'playlist',
		url => \&getTrackRadio,
		image => 'plugins/TIDAL/html/mix_MTL_svg_stream.png',
		passthrough => [{ id => $trackId }],
	} if $trackId;

	push @$items, {
		name => "$search " . cstring($client, 'ARTIST') . " '$artist'",
		type => 'link',
		url => \&search,
		image => 'html/images/artists.png',
		passthrough => [ {
			type => 'artists',
			query => $artist,
		} ],
	} if $artist;

	push @$items, {
		name => "$search " . cstring($client, 'ALBUM') . " '$album'",
		type => 'link',
		url => \&search,
		image => 'html/images/albums.png',
		passthrough => [ {
			type => 'albums',
			query => $album,
		} ],
	} if $album;

	push @$items, {
		name => "$search " . cstring($client, 'SONG') . " '$title'",
		type => 'link',
		url => \&search,
		image => 'html/images/playall.png',
		passthrough => [ {
			type => 'tracks',
			query => $title,
		} ],
	} if $title;

	# if we are playing a tidal track, then we can add it to favorites or playlists
	if ( $url =~ m|tidal://| ) {
		unshift @$items, ( {
			type => 'link',
			name => cstring($client, 'PLUGIN_TIDAL_ADD_TO_FAVORITES'),
			url => \&addPlayingToFavorites,
			passthrough => [ { url => $url } ],
			image => 'html/images/favorites.png'
		}, {
			type => 'link',
			name => cstring($client, 'PLUGIN_TIDAL_ADD_TO_PLAYLIST'),
			url => \&addPlayingToPlaylist,
			passthrough => [ { url => $url } ],
			image => 'html/images/playlists.png'
		} );
	}

	return {
		type => 'outlink',
		items => $items,
		name => cstring($client, 'PLUGIN_TIDAL_ON_TIDAL'),
	};
}

sub _completed {
	my ($client, $cb) = @_;
	$cb->({
		items => [{
			type => 'text',
			name => cstring($client, 'COMPLETE'),
		}],
	});
}

sub addPlayingToFavorites {
	my ($client, $cb, $args, $params) = @_;

	my $id = Plugins::TIDAL::ProtocolHandler::getId($params->{url});
	return _completed($client, $cb) unless $id;

	Plugins::TIDAL::Plugin::getAPIHandler($client)->updateFavorite( sub {
		_completed($client, $cb);
	}, 'add', 'track', $id );
}

sub addPlayingToPlaylist {
	my ($client, $cb, $args, $params) = @_;

	my $id = Plugins::TIDAL::ProtocolHandler::getId($params->{url});
	return _completed($client, $cb) unless $id;

	Plugins::TIDAL::InfoMenu::addToPlaylist($client, $cb, undef, { id => $id }),
}

sub artistInfoMenu {
	my ($client, $url, $artist, $remoteMeta) = @_;
	$remoteMeta ||= {};

	return _objInfoMenu( $client, $artist->extid, $artist->name || $remoteMeta->{artist} );
}

sub _objInfoMenu {
	my ( $client, $extid, $artist, $album, $track, $items ) = @_;

	# TODO - use $extid!

	$items ||= [];

	push @$items, {
		name => cstring($client, 'SEARCH'),
		url  => \&searchEverything,
		passthrough => [{
			query => join(' ', $artist, $album, $track),
		}]
	};

	my $menu;
	if ( scalar @$items == 1) {
		$menu = $items->[0];
		$menu->{name} = cstring($client, 'PLUGIN_TIDAL_ON_TIDAL');
	}
	elsif (scalar @$items) {
		$menu = {
			name  => cstring($client, 'PLUGIN_TIDAL_ON_TIDAL'),
			items => $items
		};
	}

	return $menu if $menu;
}

# e.g. "item_id:7 search:bingo", or "item_id:7_bingo.2" for what is below
sub _hasSearchText {
	my $params = shift || {};
	my $itemId = $params->{item_id};

	return unless defined $itemId;
	return $itemId =~ /^(?:f{8}\.)?\d+_/ || ($itemId =~ /^\d+$/ && defined $params->{search});
}

sub getSearches {
	my ( $client, $cb, $args, $params ) = @_;

	# Whether a text is new or a recent one, search for it with the item_id of Search
	# itself. The position in this list would change with the next search. The web UI
	# and players with a text display can't deal with an item_id here.
	my $searchAction = sub {
		my ($itemId, %params) = @_;
		return $args->{isWeb} || $args->{isButton} ? () : ( items => {
			command     => [ 'tidal', 'items' ],
			fixedParams => { menu => 'tidal', item_id => $itemId, %params },
		} );
	};

	my $items = [{
		name => cstring($client, 'PLUGIN_TIDAL_NEW_SEARCH'),
		type => 'search',
		url  => \&newSearch,
		itemActions => {
			$searchAction->( $params->{position}, search => '__TAGGEDINPUT__', cachesearch => 1 ),
		},
	}];

	foreach my $search ( @{ $prefs->get('recentSearches') || [] } ) {
		push @$items, {
			name => $search,
			type => 'link',
			url  => sub {
				my ($client, $cb, $args) = @_;

				# players with a text display get here only when the search is opened
				addRecentSearch($search) if $args->{isButton};

				$cb->({
					items => searchMenu($client, { search => lc($search) })->{items}
				});
			},
			itemActions => {
				info => {
					command     => [ 'tidal', 'recentsearches' ],
					fixedParams => { deleteMenu => $search },
				},
				$searchAction->( $params->{position} . '_' . uri_escape_utf8($search, '^A-Za-z0-9') ),
			},
		};
	}

	$cb->({ items => $items });
}

sub newSearch {
	my ( $client, $cb, $args ) = @_;

	my $items = searchMenu($client, { search => lc($args->{search}) })->{items};

	# Whoever asks for less than all items is looking for one of them, or is on
	# the way to what is below, e.g. to refresh a row on Material's home screen.
	# Players with a text display don't tell a quantity, but only ask when the
	# search is opened.
	addRecentSearch($args->{search}) if $args->{isButton} || ($args->{quantity} || 0) > @$items;

	$cb->({ items => $items });
}

sub addRecentSearch {
	my $search = shift;

	return unless defined $search && $search =~ /\S/;

	# the most recent one comes first
	my @searches = ( $search, grep { lc($_) ne lc($search) } @{ $prefs->get('recentSearches') || [] } );
	splice(@searches, MAX_RECENT_SEARCHES) if @searches > MAX_RECENT_SEARCHES;

	$prefs->set('recentSearches', \@searches);
}

sub recentSearchesCLI {
	my $request = shift;
	my $client = $request->client;

	if ( defined(my $search = $request->getParam('deleteMenu')) ) {
		my $items = [{
			text => cstring($client, 'DELETE') . cstring($client, 'COLON') . ' "' . $search . '"',
			actions => {
				go => {
					player => 0,
					cmd    => [ 'tidal', 'recentsearches' ],
					params => { delete => $search },
				},
			},
			nextWindow => 'parent',
		},{
			text => cstring($client, 'PLUGIN_TIDAL_CLEAR_SEARCH_HISTORY'),
			actions => {
				go => {
					player => 0,
					cmd    => [ 'tidal', 'recentsearches' ],
					params => { deleteAll => 1 },
				},
			},
			nextWindow => 'parent',
		}];

		$request->addResult('offset', 0);
		$request->addResult('count', scalar @$items);
		$request->addResult('item_loop', $items);
	}
	elsif ( $request->getParam('deleteAll') ) {
		$prefs->set('recentSearches', []);
	}
	elsif ( defined($search = $request->getParam('delete')) ) {
		$prefs->set('recentSearches', [ grep { $_ ne $search } @{ $prefs->get('recentSearches') || [] } ]);
	}

	$request->setStatusDone;
}

sub searchMenu {
	my ( $client, $tags ) = @_;

	my $searchParam = { query => $tags->{search} };

	return {
		name => cstring($client, 'PLUGIN_TIDAL_NAME'),
		items => [{
			name => cstring($client, 'EVERYTHING'),
			url  => \&searchEverything,
			passthrough => [ $searchParam ],
		},{
			name => cstring($client, 'PLAYLISTS'),
			url  => \&search,
			passthrough => [ { %$searchParam, type => 'playlists'	} ],
		},{
			name => cstring($client, 'ARTISTS'),
			url  => \&search,
			passthrough => [ { %$searchParam, type => 'artists' } ],
		},{
			name => cstring($client, 'ALBUMS'),
			url  => \&search,
			passthrough => [ { %$searchParam, type => 'albums' } ],
		},{
			name => cstring($client, 'SONGS'),
			url  => \&search,
			passthrough => [ { %$searchParam, type => 'tracks' } ],
		}]
	};
}

sub getCollectionPlaylists {
	my ( $client, $cb, $args, $params ) = @_;

	getAPIHandler($client)->getCollectionPlaylists(sub {
		my $items = shift;

		$items = [ map { _renderPlaylist($_) } @$items ] if $items;

		$cb->( {
			items => $items
		} );
	}, $args->{quantity} != 1 && !$args->{index} );
}

sub getFavorites {
	my ( $client, $cb, $args, $params ) = @_;

	getAPIHandler($client)->getFavorites(sub {
		my $items = shift;

		# the A-Z jump index only makes sense for the alphabetical order
		my $sorted = ($prefs->get('favoritesOrder') || '') ne 'DATE';
		$items = [ map { _renderItem($client, $_, { addArtistToTitle => 1, sorted => $sorted }) } @$items ] if $items;

		$cb->( {
			items => $items
		} );
	# Don't refresh the list between chunks of the same menu.
	}, $params->{type}, $args->{quantity} != 1 && !$args->{index} );
}

sub getArtist {
	my ( $client, $cb, $args, $params ) = @_;

	my $artistId = $params->{artistId};

	getAPIHandler($client)->getArtist(sub {
		my $artist = shift;
		$cb->( {
			items => _artistItems($client, $artist),
			metadata => _pageMetadata($artist, Plugins::TIDAL::API->thing('artist', $artist->{id}, $artist->{name})),
		} );
	}, $artistId);
}

sub getSimilarArtists {
	my ( $client, $cb, $args, $params ) = @_;

	getAPIHandler($client)->similarArtists(sub {
		my $items = shift;

		$items = [ map { _renderItem($client, $_, { addArtistToTitle => 1 }) } @$items ] if $items;

		$cb->( {
			items => $items
		} );
	}, $params->{id});
}

sub getArtistAlbums {
	my ( $client, $cb, $args, $params ) = @_;

	getAPIHandler($client)->artistAlbums(sub {
		my $items = _renderAlbums(@_);
		$cb->( {
			items => $items
		} );
	}, $params->{id}, $params->{type});
}

sub getArtistTopTracks {
	my ( $client, $cb, $args, $params ) = @_;

	getAPIHandler($client)->artistTopTracks(sub {
		my $items = _renderTracks(@_);
		$cb->( {
			items => $items
		} );
	}, $params->{id});
}

sub getTrackRadio {
	my ( $client, $cb, $args, $params ) = @_;

	getAPIHandler($client)->trackRadio(sub {
		my $items = _renderTracks(@_);
		$cb->( {
			items => $items
		} );
	}, $params->{id});
}

sub getMyMixes {
	my ( $client, $cb ) = @_;

	getAPIHandler($client)->myMixes(sub {
		my $items = [ map { _renderMix($client, $_) } @{$_[0]} ];
		$cb->( {
			items => $items
		} );
	});
}

sub getMix {
	my ( $client, $cb, $args, $params ) = @_;

	getAPIHandler($client)->mix(sub {
		my $items = _renderTracks(@_);
		$cb->( {
			items => $items
		} );
	}, $params->{id});
}

sub getAlbum {
	my ( $client, $cb, $args, $params ) = @_;

	my $api = getAPIHandler($client);

	# The tracks lack some details of the album, e.g. its artist.
	_requestAll(sub {
		my ($album, $tracks) = @_;
		$album ||= $params;

		my $metadata = _pageMetadata($album, Plugins::TIDAL::API->albumMetadata($album));
		$metadata->{year} = substr($album->{releaseDate}, 0, 4) if $album->{releaseDate};
		$metadata->{tracks} = $album->{numberOfTracks} if defined $album->{numberOfTracks};
		$metadata->{secs} = $album->{duration} if defined $album->{duration};

		$cb->( {
			items => _renderTracks($tracks),
			metadata => $metadata,
		} );
	},
		sub { $api->album(shift, $params->{id}) },
		sub { $api->albumTracks(shift, $params->{id}) },
	);
}

# run some requests at once, and call back with the first result of each
sub _requestAll {
	my ($cb, @requests) = @_;

	Async::Util::amap(
		inputs => \@requests,
		action => sub {
			my ($request, $acb) = @_;
			# amap needs a defined result
			$request->(sub { $acb->([ $_[0] ]) });
		},
		cb => sub { $cb->(map { $_->[0] } @{$_[0]}) },
	);
}

sub _pageMetadata {
	my ($item, $metadata) = @_;
	return { %$metadata, image => Plugins::TIDAL::API->getImageUrl($item, 'usePlaceholder') };
}

sub getGenres {
	my ( $client, $callback ) = @_;

	getAPIHandler($client)->genres(sub {
		my $items = [ map { _renderItem($client, $_, { handler => \&getGenreItems }) } @{$_[0]} ];

		$callback->( { items => $items } );
	});
}

sub getGenreItems {
	my ( $client, $cb, $args, $params ) = @_;
	getAPIHandler($client)->genreByType(sub {
		my $items = [ map { _renderItem($client, $_, { addArtistToTitle => 1 } ) } @{$_[0]} ];

		$cb->( {
			items => $items
		} );
	}, $params->{path}, $params->{type} );
}

sub getFeatured {
	my ( $client, $cb, $args, $params ) = @_;

	getAPIHandler($client)->featured(sub {
		my $items = [ map { _renderItem($client, $_, { handler => \&getFeaturedItem }) } @{$_[0]} ];

		$cb->( {
			items => $items
		} );
	});
}

sub getHome {
	my ( $client, $cb, $args, $params ) = @_;

	getAPIHandler($client)->home(sub {
		my $modules = shift;

		my $items = [ map {
			{
				name => $_->{title},
				type => 'link',
				url => $_->{type} eq 'HIGHLIGHT_MODULE' ? \&getHighlights : \&getModule,
				passthrough => [ { module => $_ } ],
			}
		} grep {
			my $knownType = ($_->{type} =~ MODULE_MATCH_REGEX || $_->{type} eq 'HIGHLIGHT_MODULE');

			if (main::INFOLOG && $log->is_info && !$knownType) {
				$log->info('Unknown type: ' . $_->{type} . ' - ' . $_->{title});
				main::DEBUGLOG && $log->is_debug && $log->debug(Data::Dump::dump($_));
			}

			$knownType;
		} @{$modules || []} ];

		$cb->( {
			items => $items
		} );
	} );
}

sub getHighlights {
	my ( $client, $cb, $args, $params ) = @_;

	my $module = $params->{module};
	my $items = [];

	foreach my $entry (@{$module->{highlights}}) {
		next if $entry->{item}->{type} !~ /ALBUM|PLAYLIST|MIX|TRACK/;

		my $title = $entry->{title};
		my $item = $entry->{item}->{item};

		($item) = @{Plugins::TIDAL::API->cacheTrackMetadata([ $item ])} if $entry->{item}->{type} eq 'TRACK';
		$item = _renderItem($client, $item, { addArtistToTitle => 1 });
		$item->{name} = "$title: $item->{name}" unless $entry->{item}->{type} eq 'MIX';

		push @$items, $item;
	}

	$cb->({
		image => 'plugins/TIDAL/html/personal.png',
		items => $items,
	});
}

sub getModule {
	my ( $client, $cb, $args, $params ) = @_;

	my $module = $params->{module};
	return $cb->() if $module->{type} !~ MODULE_MATCH_REGEX;

	my $items = $module->{pagedList}->{items} || $module->{items};
	$items = Plugins::TIDAL::API->cacheTrackMetadata($items) if $module->{type} eq 'TRACK_LIST';

	$items = [ map {
		my $item = $_;

		# sometimes the items are nested inside another "item" object...
		if ($item->{item} && ref $item->{item} && $item->{type} && scalar keys %$item == 2) {
			$item = $item->{item};
		}

		_renderItem($client, $item, { addArtistToTitle => 1 });
	} @$items ];

	# don't ask for more if we have all items
	unshift @$items, {
		name => $module->{showMore}->{title},
		type => 'link',
		image => __PACKAGE__->_pluginDataFor('icon'),
		url => \&getDataPage,
		passthrough => [ {
			page => $module->{pagedList}->{dataApiPath},
			limit => $module->{pagedList}->{totalNumberOfItems},
			type => $module->{type},
		} ],
	} if $module->{showMore} && @$items < $module->{pagedList}->{totalNumberOfItems};

	$cb->({
		items => $items
	});
}

sub getDataPage {
	my ( $client, $cb, $args, $params ) = @_;

	return $cb->() if $params->{type} !~ /MIX_LIST|PLAYLIST_LIST|ALBUM_LIST|TRACK_LIST/;

	getAPIHandler($client)->dataPage(sub {
		my $items = shift;

		$items = Plugins::TIDAL::API->cacheTrackMetadata($items) if $params->{type} eq 'TRACK_LIST';
		$items = [ map { _renderItem($client, $_, { addArtistToTitle => 1 }) } @$items ];

		$cb->({
			items => $items
		});
	}, $params->{page}, $params->{limit} );
}

sub getFeaturedItem {
	my ( $client, $cb, $args, $params ) = @_;

	getAPIHandler($client)->featuredItem(sub {
		my $items = [ map { _renderItem($client, $_, { addArtistToTitle => 1 }) } @{$_[0]} ];

		$cb->( {
			items => $items
		} );
	},{
		id => $params->{path},
		type => $params->{type},
	});
}

sub getMoods {
	my ( $client, $callback, $args, $params ) = @_;
	getAPIHandler($client)->moods(sub {
		my $items = [ map {
			{
				name => $_->{name},
				type => 'link',
				url => \&getMoodPlaylists,
				image => Plugins::TIDAL::API->getImageUrl($_, 'usePlaceholder', 'mood'),
				passthrough => [ { mood => $_->{path} } ],
			};
		} @{$_[0]} ];

		$callback->( { items => $items } );
	} );
}

sub getMoodPlaylists {
	my ( $client, $cb, $args, $params ) = @_;
	getAPIHandler($client)->moodPlaylists(sub {
		my $items = [ map { _renderPlaylist($_) } @{$_[0]->{items}} ];

		$cb->( {
			items => $items
		} );
	}, $params->{mood} );
}

sub getPlaylist {
	my ( $client, $cb, $args, $params ) = @_;

	my $api = getAPIHandler($client);

	# we'll only set playlist id we own it so that we can remove track later
	my $renderArgs = {
		playlistId => $params->{uuid}
	} if $api->userId eq $params->{creatorId};

	$api->playlist(sub {
		my $items = _renderTracks($_[0], $renderArgs);
		$cb->( {
			items => $items,
			name => $params->{title},
		} );
	}, $params->{uuid} );
}

sub search {
	my ($client, $cb, $args, $params) = @_;

	$args->{search} ||= $params->{query} || $params->{search};
	$args->{type}   ||= $params->{type};

	getAPIHandler($client)->search(sub {
		my $items = shift;
		$items = [ map { _renderItem($client, $_) } @$items ] if $items;

		$cb->( {
			items => $items || []
		} );
	}, $args);

}

sub searchEverything {
	my ($client, $cb, $args, $params) = @_;

	$args->{search} ||= $params->{query};

	getAPIHandler($client)->search(sub {
		my $result = shift;
		my $items = [];

		if ($result->{topHit}) {
			$result->{topHit}->{value}->{type} = $result->{topHit}->{type};
			my $hit = $result->{topHit}->{value};
			($hit) = @{Plugins::TIDAL::API->cacheTrackMetadata([ $hit ])} if Plugins::TIDAL::API->typeOfItem($hit) eq 'track';
			my $item = _renderItem($client, $hit);
			push @$items, $item if $item;
		}

		foreach my $key ("topHit", "playlists", "artists", "albums", "tracks") {
			next unless $result->{$key} && $result->{$key}->{totalNumberOfItems};

			my $entries = $key ne 'tracks' ?
						  $result->{$key}->{items} :
						  Plugins::TIDAL::API->cacheTrackMetadata($result->{$key}->{items});

			push @$items, {
				name => cstring($client, $key =~ s/tracks/songs/r),
				image => 'html/images/' . ($key ne 'tracks' ? $key : 'playall') . '.png',
				type => 'outline',
				items => [ map { _renderItem($client, $_) } @$entries ],
			}
		}

		$cb->( {
			items => $items || []
		} );
	}, $args);

}

sub _renderItem {
	my ($client, $item, $args) = @_;

	my $type = Plugins::TIDAL::API->typeOfItem($item);

	if ($type eq 'track') {
		return _renderTrack($item, $args->{addArtistToTitle}, $args->{playlistId});
	}
	elsif ($type eq 'album') {
		return _renderAlbum($item, $args->{addArtistToTitle}, $args->{sorted});
	}
	elsif ($type eq 'artist') {
		return _renderArtist($client, $item, $args);
	}
	elsif ($type eq 'playlist') {
		return _renderPlaylist($item);
	}
	elsif ($type eq 'category') {
		return _renderCategory($client, $item, $args->{handler});
	}
	elsif ($type eq 'mix') {
		return _renderMix($client, $item);
	}
}

sub _renderPlaylists {
	my $results = shift;

	return [ map {
		_renderPlaylist($_)
	} @{$results}];
}

sub _renderPlaylist {
	my $item = shift;

	return {
		name => $item->{title},
		metadata => Plugins::TIDAL::API->thing('playlist', $item->{uuid}, $item->{title}),
		menuLink => "tidal:playlist:$item->{uuid}",
		line1 => $item->{title},
		line2 => join(', ', uniq(map { $_->{name} } @{$item->{promotedArtists} || []})),
		favorites_url => 'tidal://playlist:' . $item->{uuid},
		# see note on album
		# play => 'tidal://playlist:' . $item->{uuid},
		type => 'playlist',
		url => \&getPlaylist,
		# TIDAL replaces playlist pictures: favorites and pins need a URL that follows
		image => Plugins::TIDAL::PlaylistImage->url($item, Plugins::TIDAL::API->getImageUrl($item)),
		passthrough => [ { uuid => $item->{uuid}, creatorId => $item->{creator}->{id} } ],
		itemActions => {
			info => {
				command   => ['tidal_info', 'items'],
				fixedParams => {
					type => 'playlist',
					id => $item->{uuid},
				},
			},
			play => _makeAction('play', 'playlist', $item->{uuid}),
			add => _makeAction('add', 'playlist', $item->{uuid}),
			insert => _makeAction('insert', 'playlist', $item->{uuid}),
		},
	};
}

sub _renderAlbums {
	my ($results, $addArtistToTitle) = @_;

	return [ map {
		_renderAlbum($_, $addArtistToTitle);
	} @{$results} ];
}

sub _renderAlbum {
	my ($item, $addArtistToTitle, $sorted) = @_;

	# we could also join names
	my $artist = $item->{artist} || $item->{artists}->[0] || {};
	my $metadata = Plugins::TIDAL::API->albumMetadata($item);
	$item->{title} .= ' [E]' if $item->{explicit};
	my $title = $item->{title};
	$title .= ' - ' . $artist->{name} if $addArtistToTitle;

	return {
		name => $title,
		metadata => $metadata,
		menuLink => $metadata->{link},
		line1 => $item->{title},
		line2 => $artist->{name},
		textkey => $sorted ? substr( uc($item->{title}), 0, 1 ) : undef,
		favorites_url => 'tidal://album:' . $item->{id},
		favorites_title => $item->{title} . ' - ' . $artist->{name},
		favorites_type => 'playlist',
		type => 'playlist',
		url => \&getAlbum,
		image => Plugins::TIDAL::API->getImageUrl($item, 'usePlaceholder'),
		passthrough => [{ id => $item->{id} }],
		# we need a 'play' for M(ore) to appear or set play, add and insert actions
		# play => 'tidal://album:' . $item->{id},
		itemActions => {
			info => {
				command   => ['tidal_info', 'items'],
				fixedParams => {
					type => 'album',
					id => $item->{id},
				},
			},
			play => _makeAction('play', 'album', $item->{id}),
			add => _makeAction('add', 'album', $item->{id}),
			insert => _makeAction('insert', 'album', $item->{id}),
		},
	};
}

sub _renderTracks {
	my ($tracks, $args) = @_;
	$args ||= {};

	my $index = 0;

	return [ map {
		# due to the need of an index when deleting a track from a playlist (...)
		# we insert it here for convenience, but we could search the trackId index
		# in the whole playlist which should be cached...
		_renderTrack($_, $args->{addArtistToTitle}, $args->{playlistId}, $index++);
	} @$tracks ];
}

sub _renderTrack {
	my ($item, $addArtistToTitle, $playlistId, $index) = @_;

	my $title = $item->{title};
	$title .= ' - ' . $item->{artist}->{name} if $addArtistToTitle;
	my $url = "tidal://$item->{id}." . Plugins::TIDAL::API::getFormat();

	my $fixedParams = {
		playlistId => $playlistId,
		index => $index,
	} if $playlistId;

	return {
		name => $title,
		metadata => Plugins::TIDAL::API->trackMetadata($item),
		menuLink => "tidal:track:$item->{id}",
		playAsShown => 1,
		type => 'audio',
		favorites_title => $item->{title} . ' - ' . $item->{artist}->{name},
		line1 => $item->{title},
		line2 => $item->{artist}->{name},
		on_select => 'play',
		url => $url,
		play => $url,
		playall => 1,
		image => $item->{cover},
		itemActions => {
			info => {
				command   => ['tidal_info', 'items'],
				fixedParams => {
					%{$fixedParams || {}},
					type => 'track',
					id => $item->{id},
				},
			},
		},
	};
}

sub _renderArtists {
	my ($client, $results) = @_;

	return [ map {
		_renderArtist($client, $_);
	} @{$results->{items}} ];
}

sub _artistItems {
	my ($client, $item) = @_;

	my $items = [{
		name => cstring($client, 'PLUGIN_TIDAL_TOP_TRACKS'),
		url => \&getArtistTopTracks,
		passthrough => [{ id => $item->{id} }],
	},{
		name => cstring($client, 'ALBUMS'),
		url => \&getArtistAlbums,
		passthrough => [{ id => $item->{id} }],
	},{
		name => cstring($client, 'PLUGIN_TIDAL_EP_SINGLES'),
		url => \&getArtistAlbums,
		passthrough => [{ id => $item->{id}, type => 'EPSANDSINGLES' }],
	},{
		name => cstring($client, 'COMPILATIONS'),
		url => \&getArtistAlbums,
		passthrough => [{ id => $item->{id}, type => 'COMPILATIONS' }],
	}];

	foreach (keys %{$item->{mixes} || {}}) {
		$log->warn($_) unless /^(?:TRACK|ARTIST)_MIX/;
		next unless /^(?:TRACK|ARTIST)_MIX/;
		push @$items, {
			name => cstring($client, "PLUGIN_TIDAL_$_"),
			favorites_url => 'tidal://mix:' . $item->{mixes}->{$_},
			type => 'playlist',
			url => \&getMix,
			passthrough => [{ id => $item->{mixes}->{$_} }],
		};
	}

	push @$items, {
		name => cstring($client, "PLUGIN_TIDAL_SIMILAR_ARTISTS"),
		url => \&getSimilarArtists,
		passthrough => [{ id => $item->{id} }],
	};

	return $items;
}

sub _renderArtist {
	my ($client, $item, $args) = @_;

	$args ||= {};

	my $itemActions = {
		info => {
			command   => ['tidal_info', 'items'],
			fixedParams => {
				type => 'artist',
				id => $item->{id},
			},
		},
	};

	return {
		name => $item->{name},
		metadata => Plugins::TIDAL::API->thing('artist', $item->{id}, $item->{name}),
		menuLink => "tidal:artist:$item->{id}",
		textkey => $args->{sorted} ? substr( uc($item->{name}), 0, 1 ) : undef,
		type => 'outline',
		url => \&getArtist,
		passthrough => [{ artistId => $item->{id} }],
		itemActions => $itemActions,
		image => Plugins::TIDAL::API->getImageUrl($item, 'usePlaceholder'),
	};
}

sub _renderMix {
	my ($client, $item) = @_;

	return {
		name => $item->{title},
		line1 => $item->{title},
		line2 => join(', ', uniq(map { $_->{name} } @{$item->{artists}})),
		favorites_url => 'tidal://mix:' . $item->{id},
		type => 'playlist',
		url => \&getMix,
		image => Plugins::TIDAL::API->getImageUrl($item, 'usePlaceholder'),
		passthrough => [{ id => $item->{id} }],
	};
}

sub _renderCategory {
	my ($client, $item, $renderer) = @_;

	my $path = $item->{path};
	my $items = [];

	push @$items, {
		name => cstring($client, 'PLAYLISTS'),
		type  => 'link',
		url   => $renderer,
		passthrough => [ { path => $path, type => 'playlists' } ],
	} if $item->{hasPlaylists};

	push @$items, {
		name => cstring($client, 'ARTISTS'),
		type  => 'link',
		url   => $renderer,
		passthrough => [ { path => $path, type => 'artists' } ],
	} if $item->{hasArtists};

	push @$items, {
		name => cstring($client, 'ALBUMS'),
		type  => 'link',
		url   => $renderer,
		passthrough => [ { path => $path, type => 'albums' } ],
	} if $item->{hasAlbums};

	push @$items, {
		name => cstring($client, 'SONGS'),
		type  => 'link',
		url   => $renderer,
		passthrough => [ { path => $path, type => 'tracks' } ],
	} if $item->{hasTracks};

	return {
		name => $item->{name},
		type => 'outline',
		items => $items,
		image => Plugins::TIDAL::API->getImageUrl($item, 'usePlaceholder', 'genre'),
		passthrough => [ { path => $item->{path} } ],
	};
}

sub _makeAction {
	my ($action, $type, $id) = @_;
	return {
		command => ['tidal', 'playlist', $action],
		fixedParams => { link => "tidal:$type:$id" },
	};
}

sub getAPIHandler {
	my ($client) = @_;

	my $api;

	if (ref $client) {
		$api = $client->pluginData('api');

		if ( !$api ) {
			my $userdata = Plugins::TIDAL::API->getUserdata($prefs->client($client)->get('userId'));

			# if there's no account assigned to the player, just pick one
			if ( !$userdata ) {
				my $userId = Plugins::TIDAL::API->getSomeUserId();
				$prefs->client($client)->set('userId', $userId) if $userId;
			}

			$api = $client->pluginData( api => Plugins::TIDAL::API::Async->new({
				client => $client
			}) );
		}
	}
	else {
		$api = Plugins::TIDAL::API::Async->new({
			userId => Plugins::TIDAL::API->getSomeUserId()
		});
	}

	logBacktrace("Failed to get a TIDAL API instance: $client") unless $api;

	return $api;
}

*uniq = List::Util->can('uniq') || sub {
	my %seen;
	return grep { !$seen{$_}++ } @_;
};


1;
