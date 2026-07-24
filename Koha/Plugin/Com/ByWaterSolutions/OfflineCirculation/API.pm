package Koha::Plugin::Com::ByWaterSolutions::OfflineCirculation::API;

use Modern::Perl;

use Mojo::Base 'Mojolicious::Controller';

use Mojo::Date;
use POSIX qw(strftime);

use Koha::Plugin::Com::ByWaterSolutions::OfflineCirculation;

sub get_version {
    my $c = shift->openapi->valid_input or return;

    my $plugin = Koha::Plugin::Com::ByWaterSolutions::OfflineCirculation->new();
    my $path   = $plugin->database_path;

    my $built;
    if ( -f $path ) {
        $built = strftime( '%Y-%m-%dT%H:%M:%SZ', gmtime( ( stat($path) )[9] ) );
    }

    return $c->render(
        status  => 200,
        openapi => {
            api_version    => 1,
            plugin_version => "$Koha::Plugin::Com::ByWaterSolutions::OfflineCirculation::VERSION",
            database_built => $built,
        }
    );
}

sub get_database {
    my $c = shift->openapi->valid_input or return;

    my $plugin = Koha::Plugin::Com::ByWaterSolutions::OfflineCirculation->new();
    my $path   = $plugin->database_path;

    # First use on a fresh install, before the nightly cron has run
    $plugin->build_database() unless -f $path;

    my $mtime = ( stat($path) )[9];

    # A conditional request from an up to date client costs nothing
    my $since = $c->req->headers->if_modified_since;
    if ($since) {
        my $since_epoch = Mojo::Date->new($since)->epoch;
        if ( defined $since_epoch && $mtime <= $since_epoch ) {
            return $c->rendered(304);
        }
    }

    $c->res->headers->last_modified( Mojo::Date->new($mtime) );

    return $c->render_file(
        filepath => $path,
        filename => 'borrowers.db',
    );
}

sub upload_transactions {
    my $c = shift->openapi->valid_input or return;

    my $body         = $c->req->json;
    my $branchcode   = $body->{branchcode} // q{};
    my $pending      = $body->{pending} ? 1 : 0;
    my $transactions = $body->{transactions} // [];

    # The same login userid string offline_circ/service.pl records
    my $user    = $c->stash('koha.user');
    my $user_id = $user ? $user->userid : q{};

    my $plugin = Koha::Plugin::Com::ByWaterSolutions::OfflineCirculation->new();

    my @results;
    for my $transaction (@$transactions) {
        my $result = eval { $plugin->process_transaction( $transaction, $branchcode, $pending, $user_id ) };
        if ($@) {
            my $error = "$@";
            $error =~ s/\n.*//s;
            push @results, { status => 'error', message => $error };
        } else {
            push @results, $result;
        }
    }

    return $c->render(
        status  => 200,
        openapi => { results => \@results }
    );
}

1;
