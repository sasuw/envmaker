use strict;
use warnings;
use FindBin qw($Bin);
use Test::More;

my $root = "$Bin/..";
my $ledger = 'docs/removal_ledger.md';
my @modules = qw(bin/stow_prepare.pl bin/legacy_links.pl bin/Envmaker/OverlayState.pm);
my %listed = map { $_ => 1 } @modules;
my %expected;
open my $entries, '<', "$root/$ledger" or die "$ledger: $!";
while (my $line = <$entries>) {
    next unless $line =~ /^\|\s*`([^`]+)`\s*\|\s*`(\w+)`\s*\|\s*`(unlink|rmdir|rename)`\s*\|\s*(active|removed)\s*\|/;
    my ($module, $function, $operation, $status) = ($1, $2, $3, $4);
    die "Unknown removal ledger module: $module\n" unless $listed{$module};
    next if $status eq 'removed';
    my $site = "$module $function $operation";
    die "Duplicate removal ledger entry: $site\n" if $expected{$site}++;
}
close $entries or die "$ledger: $!";

my %observed;
for my $module (@modules) {
    open my $source, '<', "$root/$module" or die "$module: $!";
    my $function = '(top level)';
    while (my $line = <$source>) {
        $function = $1 if $line =~ /^\s*sub\s+(\w+)/;
        # Ignore quoted diagnostics, command names and comments. Count direct
        # built-ins even when a call's arguments are on the next line.
        $line =~ s/'(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*"|\#.*//g;
        while ($line =~ /(?<![\w\$\@%>])\b(unlink|rmdir|rename)\b/g) {
            $observed{"$module $function $1"}++;
        }
    }
    close $source or die "$module: $!";
}

is_deeply(\%observed, \%expected, 'direct pathname removals match the active ledger');
done_testing;
