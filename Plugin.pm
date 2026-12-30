package Plugins::TIDAL::Plugin;

use strict;
use Async::Util;
use List::Util qw(first);
use Plugins::TIDAL::Menu;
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

# "tidal:favorites:albums" goes to menu_favorites with 'albums'.
my $pages = Plugins::TIDAL::Menu->new('tidal', \&handleFeed, sub { getAPIHandler($_[0])->userId });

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
	my ($client, $cb) = @_;

	if ( !Plugins::TIDAL::API->getSomeUserId() ) {
		return $cb->({
			items => [{
				name => cstring($client, 'PLUGIN_TIDAL_REQUIRES_CREDENTIALS'),
				type => 'textarea',
			}]
		});
	}

	return $pages->open(@_);
}

sub menu_root {
	my ($client, $cb, $args) = @_;

	my $items = [{
		name => cstring($client, 'HOME'),
		image => 'plugins/TIDAL/html/home.png',
		type => 'link',
		menuLink => 'tidal:home',
	},{
		name => cstring($client, 'PLUGIN_TIDAL_FEATURES'),
		image => 'plugins/TIDAL/html/featured_MTL_svg_trophy.png',
		type => 'link',
		menuLink => 'tidal:features',
	},{
		name => cstring($client, 'PLUGIN_TIDAL_MY_MIX'),
		image => 'plugins/TIDAL/html/mix_MTL_svg_stream.png',
		type => 'link',
		menuLink => 'tidal:mixes',
	},{
		name => cstring($client, 'PLAYLISTS'),
		image => 'html/images/playlists.png',
		type => 'link',
		menuLink => 'tidal:playlists',
	},{
		name => cstring($client, 'ALBUMS'),
		image => 'html/images/albums.png',
		type => 'link',
		menuLink => 'tidal:favorites:albums',
	},{
		name => cstring($client, 'SONGS'),
		image => 'html/images/playall.png',
		type => 'link',
		menuLink => 'tidal:favorites:tracks',
	},{
		name => cstring($client, 'ARTISTS'),
		image => 'html/images/artists.png',
		type => 'link',
		menuLink => 'tidal:favorites:artists',
	},{
		name  => cstring($client, 'SEARCH'),
		image => 'html/images/search.png',
		type  => 'link',
		menuLink => 'tidal:searches',
	},{
		name  => cstring($client, 'GENRES'),
		image => 'html/images/genres.png',
		type => 'link',
		menuLink => 'tidal:genres',
	},{
		name  => cstring($client, 'PLUGIN_TIDAL_MOODS'),
		image => 'plugins/TIDAL/html/moods_MTL_icon_celebration.png',
		type => 'link',
		menuLink => 'tidal:moods',
	} ];

	if ($client && scalar keys %{$prefs->get('accounts') || {}} > 1) {
		push @$items, {
			name => cstring($client, 'PLUGIN_TIDAL_SELECT_ACCOUNT'),
			image => __PACKAGE__->_pluginDataFor('icon'),
			menuLink => 'tidal:accounts',
		};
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
				return handleFeed($client, $cb, $params, { link => $items->[0]->{menuLink} });
			}

			$cb->( {
				items => $pages->rows($items)
			} );
		};

		if (my ($extId) = grep /tidal:artist:(\d+)/, @{$artistObj->extIds}) {
			return handleFeed($client, $cb, $params, { link => $extId });
		}
		else {
			return search($client, $renderer, $params, uri_escape_utf8($artistObj->name), 'artists');
		}
	}

	$cb->([{
		type  => 'text',
		title => cstring($client, 'EMPTY'),
	}]);
}

sub menu_accounts {
	my ( $client, $cb ) = @_;

	my $userId = getAPIHandler($client)->userId;
	my $items = [ map {
		my $id = $_->{userId};
		my $name = Plugins::TIDAL::API->getHumanReadableName($_);
		$name = '* ' . $name if $id == $userId;

		{
			name => $name,
			# To open something must not change anything, so this is a command. The function is for clients without them.
			jive => { actions => {
				go => { player => 0, cmd => [ 'tidal_action', 'use_account' ], params => { id => $id }, nextWindow => 'parent' },
			} },
			url => sub {
				my ($client, $cb2) = @_;
				$prefs->client($client)->set('userId', $id);

				$cb2->({ items => [{
					nextWindow => 'grandparent',
				}] });
			},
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
		image => Plugins::TIDAL::API->getImageUrl($remoteMeta, 'usePlaceholder'),
		menuLink => "tidal:album:$albumId",
	} if $albumId;

	foreach my $_artist (@$artists) {
		push @$items, _renderArtist($client, $_artist);
	}

	push @$items, {
		name => cstring($client, 'PLUGIN_TIDAL_TRACK_MIX'),
		type => 'playlist',
		image => 'plugins/TIDAL/html/mix_MTL_svg_stream.png',
		menuLink => "tidal:track_mix:$trackId",
	} if $trackId;

	push @$items, {
		name => "$search " . cstring($client, 'ARTIST') . " '$artist'",
		type => 'link',
		menuLink => $pages->textLink('search_artists', $artist),
		image => 'html/images/artists.png',
	} if $artist;

	push @$items, {
		name => "$search " . cstring($client, 'ALBUM') . " '$album'",
		type => 'link',
		menuLink => $pages->textLink('search_albums', $album),
		image => 'html/images/albums.png',
	} if $album;

	push @$items, {
		name => "$search " . cstring($client, 'SONG') . " '$title'",
		type => 'link',
		menuLink => $pages->textLink('search_songs', $title),
		image => 'html/images/playall.png',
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
		items => $pages->rows($items),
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
		menuLink => $pages->textLink('search_everything', join(' ', $artist, $album, $track)),
	};

	$pages->rows($items);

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

sub menu_searches {
	my ($client, $cb, $args) = @_;
	my @recent = @{ $prefs->get('recentSearches') || [] };
	$cb->($pages->searches($args, cstring($client, 'PLUGIN_TIDAL_NEW_SEARCH'), @recent));
}

sub menu_search {
	my ( $client, $cb, $args, $id ) = @_;
	my $text = $pages->text($id);

	# The web UI goes by the position of a recent search, so it has to stay there
	addRecentSearch($text) unless $args->{isWeb} && !defined $args->{search};

	$cb->({
		name  => $text,
		items => _searchKinds($client, $text),
	});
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

	return {
		name => cstring($client, 'PLUGIN_TIDAL_NAME'),
		items => $pages->rows(_searchKinds($client, $tags->{search})),
	};
}

sub _searchKinds {
	my ( $client, $text ) = @_;

	return [ map {
		{
			name => cstring($client, uc),
			menuLink => $pages->textLink("search_$_", lc($text)),
		}
	} qw(everything playlists artists albums songs) ];
}

sub menu_playlists {
	my ( $client, $cb, $args, $params ) = @_;

	getAPIHandler($client)->getCollectionPlaylists(sub {
		my $items = shift;

		$items = [ map { _renderPlaylist($_) } @$items ] if $items;

		$cb->( {
			items => $items
		} );
	# only the first part of a long list asks for changes: the others have to come from the same list
	}, $args->{quantity} != 1 && !$args->{index} );
}

sub menu_favorites {
	my ( $client, $cb, $args, $type ) = @_;

	getAPIHandler($client)->getFavorites(sub {
		my $items = shift;

		# the A-Z jump index only makes sense for the alphabetical order
		my $sorted = ($prefs->get('favoritesOrder') || '') ne 'DATE';
		$items = [ map { _renderItem($client, $_, { addArtistToTitle => 1, sorted => $sorted }) } @$items ] if $items;

		$cb->( {
			items => $items
		} );
	}, $type, $args->{quantity} != 1 && !$args->{index} );
}

sub menu_artist {
	my ( $client, $cb, $args, $id ) = @_;

	getAPIHandler($client)->getArtist(sub {
		my $artist = shift;
		$cb->( {
			items => _artistItems($client, $artist),
			metadata => _pageMetadata($artist, Plugins::TIDAL::API->thing('artist', $artist->{id}, $artist->{name})),
		} );
	}, $id);
}

sub menu_similar_artists {
	my ( $client, $cb, $args, $id ) = @_;

	getAPIHandler($client)->similarArtists(sub {
		my $items = shift;

		$items = [ map { _renderItem($client, $_, { addArtistToTitle => 1 }) } @$items ] if $items;

		$cb->( {
			items => $items
		} );
	}, $id);
}

sub menu_artist_compilations { menu_artist_albums(@_, 'COMPILATIONS') }
sub menu_artist_singles { menu_artist_albums(@_, 'EPSANDSINGLES') }

sub menu_artist_albums {
	my ( $client, $cb, $args, $id, $type ) = @_;

	getAPIHandler($client)->artistAlbums(sub {
		my $items = _renderAlbums(@_);
		$cb->( {
			items => $items
		} );
	}, $id, $type);
}

sub menu_artist_tracks { getArtistTopTracks(@_) }

sub getArtistTopTracks {
	my ( $client, $cb, $args, $id ) = @_;

	getAPIHandler($client)->artistTopTracks(sub {
		my $items = _renderTracks(@_);
		$cb->( {
			items => $items
		} );
	}, $id);
}

sub menu_track {
	my ( $client, $cb, $args, $id ) = @_;

	my $render = sub {
		my $track = shift || {};
		$cb->( {
			name => $track->{title},
			image => $track->{cover},
			items => _renderTracks([ $track->{id} ? $track : () ], { addArtistToTitle => 1 }),
		} );
	};

	# If songs are added one by one and we had to ask for each, the fastest answer would come first. Those of a list are cached.
	my $track = Slim::Utils::Cache->new->get("tidal_meta_$id");
	$track && $track->{title} ? $render->($track) : getAPIHandler($client)->track($render, $id);
}

sub menu_track_mix { getTrackRadio(@_) }

sub getTrackRadio {
	my ( $client, $cb, $args, $id ) = @_;

	getAPIHandler($client)->trackRadio(sub {
		my $items = _renderTracks(@_);
		$cb->( {
			items => $items
		} );
	}, $id);
}

sub menu_mixes {
	my ( $client, $cb ) = @_;

	getAPIHandler($client)->myMixes(sub {
		my $items = [ map { _renderMix($client, $_) } @{$_[0]} ];
		$cb->( {
			items => $items
		} );
	});
}

sub menu_mix { getMix(@_) }

sub getMix {
	my ( $client, $cb, $args, $id ) = @_;

	getAPIHandler($client)->mix(sub {
		my $items = _renderTracks(@_);
		$cb->( {
			# what its "More" needs to play and save it
			name => Slim::Utils::Cache->new->get("tidal_mix_$id") || cstring($client, 'PLUGIN_TIDAL_ARTIST_MIX'),
			favorites_url => "tidal://mix:$id",
			type => 'playlist',
			url => \&handleFeed,
			items => $items
		} );
	}, $id);
}

sub menu_album { getAlbum(@_) }

sub getAlbum {
	my ( $client, $cb, $args, $id ) = @_;

	my $api = getAPIHandler($client);

	# The tracks lack some details of the album, e.g. its artist.
	_requestAll(sub {
		my ($album, $tracks) = @_;
		$album ||= { id => $id };

		my $metadata = _pageMetadata($album, Plugins::TIDAL::API->albumMetadata($album));
		$metadata->{year} = substr($album->{releaseDate}, 0, 4) if $album->{releaseDate};
		$metadata->{tracks} = $album->{numberOfTracks} if defined $album->{numberOfTracks};
		$metadata->{secs} = $album->{duration} if defined $album->{duration};

		$cb->( {
			items => _renderTracks($tracks),
			metadata => $metadata,
		} );
	},
		sub { $api->album(shift, $id) },
		sub { $api->albumTracks(shift, $id) },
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

sub menu_genres {
	my ( $client, $callback ) = @_;

	getAPIHandler($client)->genres(sub {
		my $items = [ map { _renderCategory('genre', $_) } @{$_[0]} ];

		$callback->( { items => $items } );
	});
}

sub menu_genre {
	my ( $client, $cb, $args, $id ) = @_;
	my ($path, $type) = split /:/, $id;

	return getAPIHandler($client)->genres(sub {
		$cb->( {
			items => _categoryItems($client, 'genre', first { $_->{path} eq $path } @{$_[0]})
		} );
	}) if !$type;

	getAPIHandler($client)->genreByType(sub {
		my $items = [ map { _renderItem($client, $_, { addArtistToTitle => 1 } ) } @{$_[0]} ];

		$cb->( {
			items => $items
		} );
	}, $path, $type );
}

sub menu_features {
	my ( $client, $cb, $args, $params ) = @_;

	getAPIHandler($client)->featured(sub {
		my $items = [ map { _renderCategory('feature', $_) } @{$_[0]} ];

		$cb->( {
			items => $items
		} );
	});
}

sub menu_feature {
	my ( $client, $cb, $args, $id ) = @_;
	my ($path, $type) = split /:/, $id;

	return getAPIHandler($client)->featured(sub {
		$cb->( {
			items => _categoryItems($client, 'feature', first { $_->{path} eq $path } @{$_[0]})
		} );
	}) if !$type;

	getAPIHandler($client)->featuredItem(sub {
		my $items = [ map { _renderItem($client, $_, { addArtistToTitle => 1 }) } @{$_[0]} ];

		$cb->( {
			items => $items
		} );
	},{
		id => $path,
		type => $type,
	});
}

sub menu_home {
	my ( $client, $cb, $args, $params ) = @_;

	getAPIHandler($client)->home(sub {
		my $modules = shift;

		my $items = [ map {
			{
				name => $_->{title},
				type => 'link',
				menuLink => 'tidal:home_section:' . _sectionKey($_),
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

# The home page is kept for an hour. After that it may not have the section any more.
sub menu_home_all { menu_home_section(@_, \&getDataPage) }

sub menu_home_section {
	my ( $client, $cb, $args, $key, $render ) = @_;

	getAPIHandler($client)->home(sub {
		my $module = first { _sectionKey($_) eq $key } @{$_[0]};
		return $cb->() unless $module;

		$render ||= $module->{type} eq 'HIGHLIGHT_MODULE' ? \&getHighlights : \&getModule;
		$render->($client, $cb, $args, $module);
	});
}

# A personal one is known by its kind and what it is about, e.g. "BASED_ON_YOUR_INTERESTS_2:chamber%20pop"
sub _sectionKey {
	my $module = shift;
	my ($about) = ($module->{viewAll} || '') =~ /\bitemId=([^&]+)/;
	my ($uuid)  = (($module->{showMore} || {})->{apiPath} || '') =~ m{/single-module-page/[^/]+/\d+/([^/]+)};

	return join(':', grep { $_ } $module->{moduleId} || $uuid || $module->{id}, $about);
}

sub getHighlights {
	my ( $client, $cb, $args, $module ) = @_;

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
	my ( $client, $cb, $args, $module ) = @_;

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
		menuLink => 'tidal:home_all:' . _sectionKey($module),
	} if $module->{showMore} && @$items < $module->{pagedList}->{totalNumberOfItems};

	$cb->({
		items => $items
	});
}

sub getDataPage {
	my ( $client, $cb, $args, $module ) = @_;

	return $cb->() if $module->{type} !~ /MIX_LIST|PLAYLIST_LIST|ALBUM_LIST|TRACK_LIST/;

	getAPIHandler($client)->dataPage(sub {
		my $items = shift;

		$items = Plugins::TIDAL::API->cacheTrackMetadata($items) if $module->{type} eq 'TRACK_LIST';
		$items = [ map { _renderItem($client, $_, { addArtistToTitle => 1 }) } @$items ];

		$cb->({
			items => $items
		});
	}, $module->{pagedList}->{dataApiPath}, $module->{pagedList}->{totalNumberOfItems} );
}

sub menu_moods {
	my ( $client, $callback, $args, $params ) = @_;
	getAPIHandler($client)->moods(sub {
		my $items = [ map {
			{
				name => $_->{name},
				type => 'link',
				menuLink => "tidal:mood:$_->{path}",
				image => Plugins::TIDAL::API->getImageUrl($_, 'usePlaceholder', 'mood'),
			};
		} @{$_[0]} ];

		$callback->( { items => $items } );
	} );
}

sub menu_mood {
	my ( $client, $cb, $args, $path ) = @_;
	getAPIHandler($client)->moodPlaylists(sub {
		my $items = [ map { _renderPlaylist($_) } @{$_[0]->{items}} ];

		$cb->( {
			items => $items
		} );
	}, $path );
}

sub menu_playlist { getPlaylist(@_) }

sub getPlaylist {
	my ( $client, $cb, $args, $uuid ) = @_;

	my $api = getAPIHandler($client);

	$api->playlistData(sub {
		my $playlist = shift || {};

		$api->playlist(sub {
			$cb->( {
				name => $playlist->{title},
				# Only our own playlists let us remove a track.
				items => _renderTracks($_[0], { playlistId => $api->userId eq ($playlist->{creator}->{id} || 0) && $uuid }),
				metadata => _pageMetadata($playlist, Plugins::TIDAL::API->thing('playlist', $uuid, $playlist->{title})),
			} );
		}, $uuid );
	}, $uuid );
}

sub menu_search_albums { search(@_, 'albums') }
sub menu_search_artists { search(@_, 'artists') }
sub menu_search_playlists { search(@_, 'playlists') }
sub menu_search_songs { search(@_, 'tracks') }

sub search {
	my ($client, $cb, $args, $id, $type) = @_;

	getAPIHandler($client)->search(sub {
		my $items = shift;
		$items = [ map { _renderItem($client, $_) } @$items ] if $items;

		$cb->( {
			items => $items || []
		} );
	}, { search => $pages->text($id), type => $type });

}

sub menu_search_everything {
	my ($client, $cb, $args, $id) = @_;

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

		foreach my $kind (qw(playlists artists albums tracks)) {
			next unless $result->{$kind} && $result->{$kind}->{totalNumberOfItems};

			my $name = $kind =~ s/tracks/songs/r;
			push @$items, {
				name => cstring($client, uc($name)),
				image => 'html/images/' . ($kind ne 'tracks' ? $kind : 'playall') . '.png',
				type => 'outline',
				menuLink => "tidal:search_$name:$id",
			}
		}

		$cb->( {
			items => $items
		} );
	}, { search => $pages->text($id) });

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
	elsif ($type eq 'mix') {
		return _renderMix($client, $item);
	}

	return;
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
		line1 => $item->{title},
		line2 => join(', ', uniq(map { $_->{name} } @{$item->{promotedArtists} || []})),
		favorites_url => 'tidal://playlist:' . $item->{uuid},
		type => 'playlist',
		menuLink => "tidal:playlist:$item->{uuid}",
		# TIDAL replaces playlist pictures: favorites and pins need a URL that follows
		image => Plugins::TIDAL::PlaylistImage->url($item, Plugins::TIDAL::API->getImageUrl($item)),
		itemActions => {
			info => {
				command   => ['tidal_info', 'items'],
				fixedParams => {
					type => 'playlist',
					id => $item->{uuid},
				},
			},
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
		line1 => $item->{title},
		line2 => $artist->{name},
		textkey => $sorted ? substr( uc($item->{title}), 0, 1 ) : undef,
		favorites_url => 'tidal://album:' . $item->{id},
		favorites_title => $item->{title} . ' - ' . $artist->{name},
		favorites_type => 'playlist',
		type => 'playlist',
		menuLink => $metadata->{link},
		image => Plugins::TIDAL::API->getImageUrl($item, 'usePlaceholder'),
		itemActions => {
			info => {
				command   => ['tidal_info', 'items'],
				fixedParams => {
					type => 'album',
					id => $item->{id},
				},
			},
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
		type => 'audio',
		favorites_title => $item->{title} . ' - ' . $item->{artist}->{name},
		line1 => $item->{title},
		line2 => $item->{artist}->{name},
		on_select => 'play',
		menuLink => "tidal:track:$item->{id}",
		playAsShown => 1,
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
		menuLink => "tidal:artist_tracks:$item->{id}",
	},{
		name => cstring($client, 'ALBUMS'),
		menuLink => "tidal:artist_albums:$item->{id}",
	},{
		name => cstring($client, 'PLUGIN_TIDAL_EP_SINGLES'),
		menuLink => "tidal:artist_singles:$item->{id}",
	},{
		name => cstring($client, 'COMPILATIONS'),
		menuLink => "tidal:artist_compilations:$item->{id}",
	}];

	foreach (keys %{$item->{mixes} || {}}) {
		$log->warn($_) unless /^(?:TRACK|ARTIST)_MIX/;
		next unless /^(?:TRACK|ARTIST)_MIX/;
		push @$items, {
			name => cstring($client, "PLUGIN_TIDAL_$_"),
			favorites_url => 'tidal://mix:' . $item->{mixes}->{$_},
			type => 'playlist',
			menuLink => "tidal:mix:$item->{mixes}->{$_}",
		};
	}

	push @$items, {
		name => cstring($client, "PLUGIN_TIDAL_SIMILAR_ARTISTS"),
		menuLink => "tidal:similar_artists:$item->{id}",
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
		textkey => $args->{sorted} ? substr( uc($item->{name}), 0, 1 ) : undef,
		type => 'outline',
		menuLink => "tidal:artist:$item->{id}",
		itemActions => $itemActions,
		image => Plugins::TIDAL::API->getImageUrl($item, 'usePlaceholder'),
	};
}

sub _renderMix {
	my ($client, $item) = @_;

	# TIDAL doesn't tell it with the songs of a mix
	Slim::Utils::Cache->new->set("tidal_mix_$item->{id}", $item->{title}, '90 days');

	return {
		name => $item->{title},
		line1 => $item->{title},
		line2 => join(', ', uniq(map { $_->{name} } @{$item->{artists}})),
		favorites_url => 'tidal://mix:' . $item->{id},
		type => 'playlist',
		menuLink => "tidal:mix:$item->{id}",
		image => Plugins::TIDAL::API->getImageUrl($item, 'usePlaceholder'),
	};
}

sub _renderCategory {
	my ($kind, $item) = @_;

	return {
		name => $item->{name},
		type => 'link',
		menuLink => "tidal:$kind:$item->{path}",
		image => Plugins::TIDAL::API->getImageUrl($item, 'usePlaceholder', 'genre'),
	};
}

sub _categoryItems {
	my ($client, $kind, $item) = @_;

	return [ map {
		{
			name => cstring($client, $_ eq 'Tracks' ? 'SONGS' : uc($_)),
			type => 'link',
			menuLink => "tidal:$kind:$item->{path}:" . lc($_),
		}
	} grep { $item->{"has$_"} } qw(Playlists Artists Albums Tracks) ];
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
