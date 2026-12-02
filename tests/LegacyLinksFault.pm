package LegacyLinksFault;
# Test-only fault injection for bin/legacy_links.pl, loaded through
# PERL5OPT=-MLegacyLinksFault with PERL5LIB pointing at tests/. It is inert
# unless DFT_TEST_FAULT names a fault, and each fault fires once:
#
#   readdir-eio:NAME    reading the directory whose basename is NAME fails (EIO)
#   lstat-eio:NAME      inspecting the entry NAME fails (EIO)
#   swap-dir:NAME:DEST  right after the directory NAME is inspected, it is
#                       renamed to NAME.moved and replaced by a symlink to DEST,
#                       or by a new empty directory when DEST is empty
#
# Used by tests/envmaker_regression.sh; never loaded by envmaker itself.
use strict;
use warnings;
use Cwd ();
use Errno qw(EIO);
use File::Basename ();
use Time::HiRes ();

my ($kind, $name, $destination) = split /:/, ($ENV{DFT_TEST_FAULT} || ''), 3;
my $fired = 0;

if (($kind || '') eq 'readdir-eio') {
    no warnings 'once';
    *CORE::GLOBAL::readdir = sub (*) {
        my ($handle) = @_;
        if (!$fired && File::Basename::basename(Cwd::getcwd()) eq $name) {
            $fired = 1;
            $! = EIO;
            return;
        }
        return CORE::readdir($handle);
    };
}
if (($kind || '') eq 'lstat-eio' || ($kind || '') eq 'swap-dir') {
    no warnings 'redefine';
    my $original = \&Time::HiRes::lstat;
    *Time::HiRes::lstat = sub (;$) {
        my ($path) = @_;
        if (!$fired && defined $path && $path eq $name) {
            $fired = 1;
            if ($kind eq 'lstat-eio') { $! = EIO; return (); }
            my @result = $original->($path);
            rename $path, "$path.moved" or die "fault injection: rename $path: $!\n";
            if (length($destination // '')) {
                symlink $destination, $path or die "fault injection: symlink $path: $!\n";
            } else {
                mkdir $path or die "fault injection: mkdir $path: $!\n";
            }
            return @result;
        }
        return $original->(@_);
    };
}

1;
