use strict;
use warnings;
use Errno qw(ENOENT);
use Fcntl qw(:DEFAULT :flock :mode);
use File::Basename qw(dirname basename);
use lib File::Basename::dirname(__FILE__);
use Envmaker::TargetGuard;

sub register_checkout {
    my ($registry, $checkout) = @_;
    $checkout !~ /\n/ or die "checkout path cannot be stored on one registry line\n";

    # Pin the directory for temporary creation and rename. The registry
    # itself must be a regular file owned by the invoking user.
    my $name = basename($registry);
    if (!chdir dirname($registry)) {
        return 0 if $! == ENOENT;
        die "cannot enter registry directory: $!\n";
    }
    my @original = lstat $name;
    return 0 if !@original && $! == ENOENT;
    @original or die "cannot inspect registry: $!\n";
    !S_ISLNK($original[2]) or die "registry is a symlink\n";
    S_ISREG($original[2]) or die "registry is not a regular file\n";
    $original[4] == $< or die "registry is not owned by the invoking user\n";

    sysopen(my $input, $name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        or die "cannot open registry: $!\n";
    flock($input, LOCK_EX | LOCK_NB) or die "cannot lock registry: $!\n";
    my @opened = stat $input;
    @opened && $opened[0] == $original[0] && $opened[1] == $original[1]
        && S_ISREG($opened[2]) && $opened[4] == $<
        or die "registry changed before reading\n";

    my $snapshot = Envmaker::TargetGuard::file_snapshot($name, $input);
    my ($before, $after, $seen) = ($snapshot->{bytes}, '', 0);
    my $entry = qq{envmaker.checkout="$checkout"};
    for my $line (split /(?<=\n)/, $before) {
        if ($line =~ /\A[[:space:]]*envmaker\.checkout[[:space:]]*=/) {
            $after .= $entry . ($line =~ /(\r?\n)\z/ ? $1 : '') unless $seen++;
        } else {
            $after .= $line;
        }
    }
    if (!$seen) {
        $after .= "\n" if length($after) && $after !~ /\n\z/;
        $after .= "$entry\n";
    }
    return 1 if $before eq $after;

    Envmaker::TargetGuard::publish_staged_file('.config.XXXXXX', '.', $name, sub {
        my ($fh, $temporary) = @_;
        binmode $fh or die "cannot set binary mode for temporary registry: $!\n";
        print {$fh} $after or die "cannot write temporary registry: $!\n";
        $fh->flush && $fh->sync or die "cannot sync temporary registry: $!\n";
        close $fh or die "cannot close temporary registry: $!\n";
        chmod(S_IMODE($opened[2]), $temporary)
            or die "cannot preserve registry mode: $!\n";

        Envmaker::TargetGuard::require_file_snapshot($name, $snapshot,
            "registry changed before replacement: $registry; reconcile before retrying",
            0, 1, 2, 4, 7, 9, 10);
    }, sub { die "cannot replace registry: $!\n"; });
    return 1;
}

my ($registry, $checkout) = @ARGV;
my $registered = eval { register_checkout($registry, $checkout) };
if ($@) {
    warn "Warning: envmaker could not register its checkout in $registry: $@";
    exit 1;
}
print STDERR "envmaker: checkout registration skipped because $registry does not exist.\n"
    unless $registered;
