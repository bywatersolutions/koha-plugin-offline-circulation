#!/usr/bin/perl

use Modern::Perl;

use Test::More tests => 11;

use DBI;

use Koha::Database;
use t::lib::TestBuilder;

use_ok('Koha::Plugin::Com::ByWaterSolutions::OfflineCirculation');

# Instantiating triggers install, whose DDL would implicitly commit a
# transaction, so do it before txn_begin
my $plugin = Koha::Plugin::Com::ByWaterSolutions::OfflineCirculation->new();
ok( $plugin, 'Plugin instantiated' );

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;

$schema->storage->txn_begin;

my $library = $builder->build_object( { class => 'Koha::Libraries' } );
my $patron  = $builder->build_object(
    {
        class => 'Koha::Patrons',
        value => { cardnumber => 'KOCPLUGINTEST', surname => "O'Brien", firstname => 'Testy' }
    }
);
$builder->build(
    {
        source => 'Accountline',
        value  => { borrowernumber => $patron->borrowernumber, amountoutstanding => 5.50 }
    }
);

my $item     = $builder->build_sample_item;
my $checkout = $builder->build_object(
    {
        class => 'Koha::Checkouts',
        value => { borrowernumber => $patron->borrowernumber, itemnumber => $item->itemnumber }
    }
);

my $path = $plugin->build_database();
ok( -f $path, 'borrowers.db built' );

my $sqlite = DBI->connect( "dbi:SQLite:dbname=$path", q{}, q{} );
my ( $surname, $fines ) = $sqlite->selectrow_array(
    q{SELECT surname, total_fines FROM borrowers WHERE cardnumber = ?},
    undef, 'KOCPLUGINTEST'
);
is( $surname, "O'Brien", 'Seeded patron is in the SQLite database' );
cmp_ok( $fines, '==', 5.50, 'total_fines is computed from accountlines' );

my ($issue_count) = $sqlite->selectrow_array(
    q{SELECT COUNT(*) FROM issues WHERE borrowernumber = ?},
    undef, $patron->borrowernumber
);
is( $issue_count, 1, 'Checkout is in the issues table' );
$sqlite->disconnect;

my $transaction = {
    timestamp => '2026-07-24T12:00:00Z',
    action    => 'return',
    barcode   => $item->barcode,
};

my $result = $plugin->process_transaction( $transaction, $library->branchcode, 1, undef );
is( $result->{status}, 'queued', 'Pending transaction is queued' );

my $pending_count =
    $schema->resultset('PendingOfflineOperation')->search( { barcode => $item->barcode } )->count;
is( $pending_count, 1, 'Row created in pending_offline_operations' );

my $repeat = $plugin->process_transaction( $transaction, $library->branchcode, 1, undef );
is( $repeat->{status}, 'skipped', 'Identical transaction is skipped' );
like( $repeat->{message}, qr/Already processed/, 'Skip message explains why' );

$pending_count =
    $schema->resultset('PendingOfflineOperation')->search( { barcode => $item->barcode } )->count;
is( $pending_count, 1, 'Still only one queued row after the repeat' );

$schema->storage->txn_rollback;

unlink $path;
unlink "$path.tmp";
