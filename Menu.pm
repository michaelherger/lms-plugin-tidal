package Plugins::TIDAL::Menu;

use strict;
use Tie::Cache::LRU;
use URI::Escape qw(uri_escape_utf8 uri_unescape);

# A plugin-local copy so the same plugin works on older LMS. Only the package name differs.
# menu_list($client, $cb, $args, $id) answers "service:list:id". Only menu_* subs are public.
sub new {
	my ($class, $service, $feed, $account) = @_;
	tie my %pages, 'Tie::Cache::LRU', 64;
	return bless { plugin => scalar caller, service => $service, feed => $feed, account => $account, pages => \%pages }, $class;
}

sub open {
	my ($self, $client, $cb, $args, $row) = @_;
	my $service = $self->{service};
	my $params = $args->{params} || {};
	my $link = ($row && $row->{link}) || $params->{link};

	unless ($link) {
		return $self->{plugin}->can('menu_root')->($client, sub {
			my $page = shift;
			$self->rows($page->{items}, $args);
			$cb->($page);
		}, $args);
	}

	if ($link eq "$service:search") {
		$link = $self->textLink('search', $args->{search} // $params->{search} // '');
	}

	my ($name, $id) = $link =~ /\A\Q$service\E:([a-z][a-z0-9_]*)(?::(.*))?\z/;
	my $open = $name && $self->{plugin}->can("menu_$name");
	return $cb->({ items => [] }) unless $open && $name ne 'root';

	# Only reuse a page for its children. Reopening the page itself must be fresh.
	# Format depends on the player; a player can switch accounts and user interfaces.
	my $key = join ' ', $client ? $client->id : '', $self->{account}->($client) // '',
		$args->{isWeb} ? 'web' : $args->{isButton} ? 'buttons' : 'menu', $link;
	if (!($row && $row->{link}) && defined $params->{item_id} && (my $page = $self->{pages}->{$key})) {
		return $cb->(_copy($page));
	}

	$open->($client, sub {
		my $data = shift || {};
		$data = { items => $data } if ref $data eq 'ARRAY';
		my $page = $self->{pages}->{$key} = {
			%$data,
			items => $self->rows($data->{items}, $args),
			query => { link => $link },
			$args->{isButton} ? ( type => 'opml' ) : (),
		};
		$cb->(_copy($page));
	}, $args, $id);
}

# Also used by entries into a plugin from outside its own menu, e.g. a library artist.
sub rows {
	my ($self, $items, $args) = @_;
	my $isMenu = $args && !$args->{isWeb} && !$args->{isButton};
	my $legacy = !Slim::Control::XMLBrowser->can('_linkActions');

	foreach my $item (@{$items || []}) {
		$self->rows($item->{items}, $args) if $item->{items};
		next unless $item->{menuLink} && !$item->{url};

		# The classic web UI and text displays still follow callbacks, even on new LMS.
		my $link = { link => $item->{menuLink} };
		$item->{url} = $self->{feed};
		$item->{passthrough} = [ $link ];
		next unless $legacy;

		my %commands = ($item->{type} || '') eq 'playlist'
			? map { $_ => ['playlist', $_] } qw(play add insert)
			: $isMenu ? (items => ['items']) : ();
		$item->{itemActions}->{$_} ||= { command => [$self->{service}, @{$commands{$_}}], fixedParams => $link } foreach keys %commands;
	}

	return $items || [];
}

# A typed search and a saved one open the same page. The old web UI and text
# players send the text themselves; a menu command needs a placeholder for it.
sub searches {
	my ($self, $args, $title, @recent) = @_;
	my $service = $self->{service};

	my $prompt = { name => $title, type => 'search', menuLink => "$service:search" };
	$prompt->{itemActions}->{items} = {
		command => [$service, 'items'],
		fixedParams => { link => "$service:search", search => '__TAGGEDINPUT__', cachesearch => 1 },
	} unless $args->{isWeb} || $args->{isButton};

	return { items => [ $prompt, map { {
		name => $_,
		type => 'link',
		menuLink => $self->textLink('search', $_),
		itemActions => {
			info => { command => [$service, 'recentsearches'], fixedParams => { deleteMenu => $_ } },
		},
	} } @recent ] };
}

sub textLink {
	my ($self, $name, $text) = @_;
	return "$self->{service}:$name:" . uri_escape_utf8($text, '^A-Za-z0-9');
}

sub text {
	return Slim::Utils::Unicode::utf8on(uri_unescape($_[1]));
}

# XMLBrowser writes the children it fetches into the row it found.
sub _copy {
	my $page = shift;
	return { %$page, items => [ map { $_->{items} ? _copy($_) : { %$_ } } @{$page->{items}} ] };
}

1;
