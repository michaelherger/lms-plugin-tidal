#!/usr/bin/perl
use strict;
use warnings;
use File::Spec;
use FindBin;
use Test::More;

BEGIN {
	sub main::WEBUI () { 0 }
	sub main::INFOLOG () { 0 }
	sub main::DEBUGLOG () { 0 }
	$INC{$_} = __FILE__ for qw(
		Async/Util.pm Slim/Plugin/OPMLBased.pm Slim/Utils/Log.pm
		Slim/Utils/Misc.pm Slim/Utils/Prefs.pm Slim/Utils/Strings.pm
		Plugins/TIDAL/API/Async.pm Plugins/TIDAL/API/Auth.pm
		Plugins/TIDAL/ProtocolHandler.pm
	);
}

{
	package TestPrefs;
	sub migrate {}
	sub init {}
	sub setChange {}
	sub setValidate {}
	sub set { $_[0]{$_[1]} = $_[2] }
	sub get { $_[0]{$_[1]} }

	package Slim::Utils::Prefs;
	our $prefs = bless {}, 'TestPrefs';
	sub import {
		no strict 'refs';
		*{caller() . '::preferences'} = sub { $prefs };
	}

	package Slim::Utils::Log;
	sub addLogCategory { bless {}, 'TestLog' }
	package TestLog;
	sub warn { push @main::warnings, $_[1] }

	package Slim::Utils::Strings;
	sub import {}
	package Slim::Utils::Misc;
	sub addFindBinPaths {}
	package Slim::Plugin::OPMLBased;
	sub initPlugin {}
	sub _pluginDataFor { File::Spec->catdir($FindBin::Bin, 'wrong-manifest-directory') }
	package Plugins::TIDAL::API::Auth;
	sub init {}
	package Slim::Player::ProtocolHandlers;
	sub registerHandler {}
	package Slim::Music::Import;
	sub addImporter {}
	package Slim::Menu::TrackInfo;
	sub registerInfoProvider {}
	package Slim::Menu::ArtistInfo;
	sub registerInfoProvider {}
	package Slim::Menu::AlbumInfo;
	sub registerInfoProvider {}
	package Slim::Menu::GlobalSearch;
	sub registerInfoProvider {}
}

our @warnings;
my $root = File::Spec->rel2abs(File::Spec->catdir($FindBin::Bin, '..'));
require File::Spec->catfile($root, 'Plugin.pm');
Plugins::TIDAL::Plugin->initPlugin;
is($Slim::Utils::Prefs::prefs->get('dashConverter'), File::Spec->catfile($root, 'Bin', 'mpd-to-flac'),
	'converter is located beside the loaded module, not the manifest directory');
ok(-r $Slim::Utils::Prefs::prefs->get('dashConverter'), 'configured converter is readable');
is_deeply(\@warnings, [], 'readable converter produces no warning');

done_testing();
