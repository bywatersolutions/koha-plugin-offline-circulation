package Koha::Plugin::Com::ByWaterSolutions::OfflineCirculation;

use Modern::Perl;

use base qw(Koha::Plugins::Base);

use C4::Circulation qw(AddOfflineOperation ProcessOfflineOperation);
use C4::Context;
use C4::Installer qw(TableExists);
use Koha::DateUtils qw(dt_from_string);

use DateTime::TimeZone;
use DBI;
use Digest::SHA qw(sha256_hex);
use File::Path qw(make_path);
use JSON qw(decode_json);

our $VERSION         = "{VERSION}";
our $MINIMUM_VERSION = "{MINIMUM_VERSION}";

our $metadata = {
    name            => 'Offline Circulation',
    author          => 'Kyle M Hall',
    date_authored   => '2026-07-24',
    date_updated    => "1900-01-01",
    minimum_version => $MINIMUM_VERSION,
    maximum_version => undef,
    version         => $VERSION,
    description     => 'Companion plugin for the Koha Offline Circulation desktop app. '
        . 'Builds the borrowers database nightly and provides API endpoints for '
        . 'downloading it and for uploading transactions with duplicate protection.',
};

sub new {
    my ( $class, $args ) = @_;

    $args->{'metadata'} = $metadata;
    $args->{'metadata'}->{'class'} = $class;

    my $self = $class->SUPER::new($args);

    return $self;
}

sub install {
    my ( $self, $args ) = @_;

    make_path( $self->database_directory );

    my $table = $self->get_qualified_table_name('seen');
    unless ( TableExists($table) ) {
        C4::Context->dbh->do(
            qq{
            CREATE TABLE $table (
                digest CHAR(64) NOT NULL PRIMARY KEY,
                result VARCHAR(191) NOT NULL,
                seen_on DATETIME NOT NULL
            ) ENGINE = INNODB
        }
        );
    }

    return 1;
}

sub upgrade {
    my ( $self, $args ) = @_;

    return 1;
}

sub uninstall {
    my ( $self, $args ) = @_;

    my $table = $self->get_qualified_table_name('seen');
    C4::Context->dbh->do("DROP TABLE IF EXISTS $table");

    return 1;
}

sub api_namespace {
    my ($self) = @_;

    return 'offlinecirc';
}

sub api_routes {
    my ( $self, $args ) = @_;

    return decode_json( $self->mbf_read('openapi.json') );
}

sub cronjob_nightly {
    my ($self) = @_;

    $self->build_database();
}

sub database_directory {
    my ($self) = @_;

    my $instance = C4::Context->config('database');
    $instance =~ s/^koha_//;

    return "/var/lib/koha/$instance/offline_circ";
}

sub database_path {
    my ($self) = @_;

    return $self->database_directory . "/borrowers.db";
}

=head3 build_database

Builds the SQLite borrowers database the desktop app consumes. The
schema and queries match the app's documented saved reports and the
long standing create_koc_db.pl cronjob.

=cut

sub build_database {
    my ($self) = @_;

    my $directory = $self->database_directory;
    make_path($directory) unless -d $directory;

    my $path     = $self->database_path;
    my $tmp_path = "$path.tmp";
    unlink $tmp_path;

    my $sqlite = DBI->connect( "dbi:SQLite:dbname=$tmp_path", q{}, q{}, { RaiseError => 1, AutoCommit => 0 } );

    $sqlite->do(
        q{ CREATE TABLE borrowers ( borrowernumber INTEGER PRIMARY KEY, cardnumber TEXT,
           surname TEXT, firstname TEXT, address TEXT, city TEXT, phone TEXT,
           dateofbirth TEXT, total_fines REAL ) }
    );
    $sqlite->do(q{ CREATE INDEX borrowers_cardnumber ON borrowers ( cardnumber ) });
    $sqlite->do(
        q{ CREATE TABLE issues ( borrowernumber INTEGER, date_due TEXT,
           itemcallnumber TEXT, title TEXT, itemtype TEXT ) }
    );
    $sqlite->do(q{ CREATE INDEX issues_borrowernumber ON issues ( borrowernumber ) });

    my $dbh = C4::Context->dbh;

    my $borrowers_sth = $dbh->prepare(
        q{
        SELECT b.borrowernumber, b.cardnumber, b.surname, b.firstname, b.address, b.city,
               b.phone, b.dateofbirth,
               COALESCE( ( SELECT SUM(a.amountoutstanding) FROM accountlines a
                           WHERE a.borrowernumber = b.borrowernumber ), 0 ) AS total_fines
        FROM borrowers b
    }
    );
    $borrowers_sth->execute();

    my $insert_borrower = $sqlite->prepare(q{ INSERT INTO borrowers VALUES ( ?, ?, ?, ?, ?, ?, ?, ?, ? ) });
    while ( my @row = $borrowers_sth->fetchrow_array ) {
        $insert_borrower->execute(@row);
    }

    my $issues_sth = $dbh->prepare(
        q{
        SELECT i.borrowernumber, i.date_due, it.itemcallnumber, bib.title,
               COALESCE( it.itype, bi.itemtype ) AS itemtype
        FROM issues i
        JOIN items it ON it.itemnumber = i.itemnumber
        JOIN biblio bib ON bib.biblionumber = it.biblionumber
        JOIN biblioitems bi ON bi.biblionumber = bib.biblionumber
    }
    );
    $issues_sth->execute();

    my $insert_issue = $sqlite->prepare(q{ INSERT INTO issues VALUES ( ?, ?, ?, ?, ? ) });
    while ( my @row = $issues_sth->fetchrow_array ) {
        $insert_issue->execute(@row);
    }

    $sqlite->commit;
    $sqlite->disconnect;

    # The old database stays in place until the new one is complete
    rename( $tmp_path, $path ) or die "Could not replace $path: $!";

    return $path;
}

=head3 process_transaction

Processes one uploaded transaction, with duplicate protection. A
digest of the transaction's content identifies it, so retrying an
upload can never process the same transaction twice. Only successful
transactions are recorded, a rejected one stays eligible for retry.

=cut

sub process_transaction {
    my ( $self, $transaction, $branchcode, $pending, $user_id ) = @_;

    $user_id //= q{};

    my $action     = $transaction->{action}     // q{};
    my $timestamp  = $transaction->{timestamp}  // q{};
    my $cardnumber = $transaction->{cardnumber} // q{};
    my $barcode    = $transaction->{barcode}    // q{};
    my $amount     = $transaction->{amount}     // q{};

    my $digest = sha256_hex( join( "\x1f", $branchcode, $timestamp, $action, $cardnumber, $barcode, $amount ) );

    my $dbh   = C4::Context->dbh;
    my $table = $self->get_qualified_table_name('seen');

    my ($previous) = $dbh->selectrow_array( "SELECT result FROM $table WHERE digest = ?", undef, $digest );
    if ( defined $previous ) {
        return { status => 'skipped', message => "Already processed: $previous" };
    }

    # The desktop app sends UTC, Koha stores local time
    my $dt = dt_from_string( $timestamp, 'iso', DateTime::TimeZone->new( name => 'UTC' ) );
    $dt->set_time_zone( C4::Context->tz );
    my $local_timestamp = $dt->ymd('-') . ' ' . $dt->hms(':');

    # The amount column is a decimal, non payments send no amount
    my $amount_value = length($amount) ? $amount : 0;

    my ( $status, $message );
    if ($pending) {
        AddOfflineOperation( $user_id, $branchcode, $local_timestamp, $action, $barcode, $cardnumber, $amount_value );
        ( $status, $message ) = ( 'queued', 'Added to the pending offline circulation queue' );
    } else {
        my $result = ProcessOfflineOperation(
            {
                userid     => $user_id,
                branchcode => $branchcode,
                timestamp  => $local_timestamp,
                action     => $action,
                barcode    => $barcode,
                cardnumber => $cardnumber,
                amount     => $amount_value,
            }
        );
        if ( $result && $result =~ /^Success/ ) {
            ( $status, $message ) = ( 'processed', $result );
        } else {
            return { status => 'error', message => $result // 'Unknown error' };
        }
    }

    $dbh->do(
        "INSERT INTO $table ( digest, result, seen_on ) VALUES ( ?, ?, NOW() )",
        undef, $digest, $message
    );

    return { status => $status, message => $message };
}

1;
