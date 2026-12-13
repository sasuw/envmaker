use strict;
use warnings;
use File::Spec;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use JSON::PP qw(decode_json);
use Test::More;

# Scan direct calls in the retained op trees of trusted repository files.
# Compile-time code (including BEGIN/use) runs, but the main program does not.
# Perl may discard code during optimization. String eval, runtime-generated
# code, indirect calls through references or goto &, and AUTOLOAD are outside
# this check.
my $root = "$Bin/..";

sub scan_removals {
    my ($module, $source) = @_;
    my $file = File::Spec->rel2abs($source);
    open my $child, '-|', $^X, "-I$Bin", "-I$root/bin", '-MO=-qq,RemovalLedger', $file
        or die "$module: cannot start removal scan: $!";
    my $json = do { local $/; <$child> };
    unless (close $child) {
        my $status = $? & 127 ? 'signal ' . ($? & 127) : 'exit ' . ($? >> 8);
        die "$module: removal scan failed ($status)\n";
    }
    my $result = eval { decode_json($json // '') };
    die "$module: removal scan returned no complete result\n"
        unless ref($result) eq 'ARRAY' && @$result == 2
            && $result->[0] eq 'removal-ledger-v1' && ref($result->[1]) eq 'HASH';

    my %observed;
    while (my ($function, $counts) = each %{$result->[1]}) {
        while (my ($operation, $count) = each %$counts) {
            $observed{"$module $function $operation"} = $count;
        }
    }
    return \%observed;
}

sub ledger_differences {
    my ($observed, $expected) = @_;
    my %sites = (%$observed, %$expected);
    my @differences;
    for my $site (sort keys %sites) {
        my $actual = $observed->{$site} // 0;
        my $listed = $expected->{$site} // 0;
        next if $actual == $listed;
        push @differences, $listed ? "$site: observed $actual, listed $listed" : "Unlisted site: $site";
    }
    return \@differences;
}

my $fixtures = tempdir('removal-ledger-XXXXXX', TMPDIR => 1, CLEANUP => 1);

sub write_fixture {
    my ($name, $source) = @_;
    my $file = "$fixtures/$name";
    open my $out, '>', $file or die "$file: $!";
    print {$out} $source or die "$file: $!";
    close $out or die "$file: $!";
    return $file;
}

sub scan_fixture {
    my ($source) = @_;
    my $file = write_fixture('fixture.pl', <<'PERL' . $source);
use strict;
our ($self, %h, $k, @a, $f, $g, $x, $y, $a, $b, @lines, $skip, $fh,
     @items, $r, $default, $ref, $path, $from, $to, @unlink, $s, $count,
     %table, $other);
PERL
    return scan_removals('fixture.pl', $file);
}

my @scanner_cases = (
    ['labeled block before a bare match', 'f', 1, <<'PERL'],
sub f {
    LOOP: { last LOOP if $x; }
    /#/ and unlink $f;
}
PERL
    ['bareword print handle before a bare match', 'f', 1,
        'sub f { print STDERR /#/; unlink $f; }'],
    ['executable substitution replacement', 'f', 1,
        'sub f { $x =~ s{foo}{unlink $f}e; }'],
    ['regex code block', 'f', 1, 'sub f { $x =~ /foo(?{ unlink $f })/; }'],
    ['constant-folded branch and ordinary call', 'f', 1,
        'sub f { unlink $g if 0; unlink $f; }'],
    ['POD and an end marker', 'f', 1, <<'PERL'],
=pod

Don't unlink $g.

=cut

sub f { unlink $f; }
__END__
Don't unlink $g.
PERL
    ['data marker and autoquoted barewords', 'f', 0, <<'PERL'],
sub f { my %operations = (unlink => 1, rmdir => 2, rename => 3, remove_tree => 4); }
__DATA__
Don't unlink $g.
PERL
    ['arrow chain', 'f', 1, 'sub f { my $v = $self->{a}{m}; unlink $f; }'],
    ['bare key chain', 'f', 1, 'sub f { my $v = $h{a}{m}; unlink $f; }'],
    ['dynamic key chain', 'f', 1, 'sub f { my $v = $h{$k}{m}; unlink $f; }'],
    ['array and hash chain', 'f', 1, 'sub f { my $v = $a[0]{m}; unlink $f; }'],
    ['negative key', 'f', 1, 'sub f { my $v = $h{-m}; unlink $f; }'],
    ['key on next line', 'f', 1, <<'PERL'],
sub f { my $v = $h
    {m}; unlink $f; }
PERL
    ['two calls after chained key', 'f', 2,
        'sub f { my $v = $h{a}{s}; if ($x) { unlink $f; } if ($y) { unlink $g; } }'],
    ['operation name as key', 'f', 0, 'sub f { my $v = $h{a}{unlink}; }'],
    ['sub name on next line', 's', 1, <<'PERL'],
sub
s {
    unlink $f;
}
PERL
    ['bare match before later division', 'f', 1,
        'sub f { if ($x) { return; } /foo.*/; unlink $f; my $y = $a / $b; }'],
    ['match after an inner control block', 'f', 1,
        'sub f { for my $l (@lines) { if ($skip) { next; } /#/ and unlink $f; } }'],
    ['match after else', 'f', 1, 'sub f { if ($a) { 1 } else { 2 } /#/ and unlink $f; }'],
    ['operation name in match after block', 'f', 0, 'sub f { if ($x) { return; } /unlink/; }'],
    ['match after scalar', 'f', 1, 'sub f { my $m = scalar(/#/); unlink $f; }'],
    ['match after defined', 'f', 1, 'sub f { if (defined(/#/)) { unlink $f; } }'],
    ['match after print handle, with division and defined-or', 'f', 1, <<'PERL'],
sub f {
    print $fh /#/;
    print {$fh} /unlink/;
    print $fh / 2;
    print @items /2;
    print $$r /2;
    print $fh // $default;
    unlink $f;
}
PERL
    ['division after expression braces', 'f', 1, <<'PERL'],
sub f {
    my $ratio = $h{$k} / 2 + $#{$r} / 2 + do { 6 } / 2 + eval { 8 } / 2;
    unlink $f;
}
PERL
    ['bare heredoc with apostrophes', 'f', 1, <<'PERL'],
sub f {
    my $s = <<EOF;
don't touch
EOF
    unlink $b; # won't fail
}
PERL
    ['indented quoted heredoc with apostrophes', 'f', 1, <<'PERL'],
sub f {
    my $s = <<~'EOF';
    don't touch
    EOF
    unlink $b; # won't fail
}
PERL
    ['operation name in bare heredoc', 'f', 1, <<'PERL'],
sub f {
    my $s = <<EOF;
unlink $a;
EOF
    unlink $b;
}
PERL
    ['operation name in indented quoted heredoc', 'f', 1, <<'PERL'],
sub f {
    my $s = <<~'EOF';
    unlink $a;
    EOF
    unlink $b;
}
PERL
    ['operation name in spaced heredoc', 'f', 1, <<'PERL'],
sub f {
    my $s = << 'EOF';
unlink $a;
EOF
    unlink $b;
}
PERL
    ['unmatched apostrophe in heredoc', 'f', 1, <<'PERL'],
sub f {
    my $s = <<EOF;
don't unlink $a;
EOF
    unlink $b;
}
PERL
    ['queued indented and backtick heredocs with bitshift', 'f', 2, <<'PERL'],
sub f {
    my ($s, $cmd) = (<<~TEXT, <<`CMD`); unlink $a;
    don't unlink
    TEXT
rename $a, $b;
CMD
    my $shift = $a << 2;
    unlink $b;
}
PERL
    ['comment before replacement', 'f', 1, <<'PERL'],
sub f {
    $x =~ s{a} # comment
        {b};
    unlink $f; # end
}
PERL
    ['comment before transliteration replacement', 'f', 1, <<'PERL'],
sub f {
    $x =~ tr{a} # comment
        {b};
    unlink $f;
}
PERL
    ['consecutive comments before quote delimiter', 'f', 1, <<'PERL'],
sub f {
    my $s = q # c1
# c2
    {unlink};
    unlink $f;
}
PERL
    ['comments and adjacent hash delimiters', 'f', 1, <<'PERL'],
sub f {
    $x =~ y{a} # comment
# another comment
        {b};
    $x =~ s{a}#unlink#;
    my $s = q#unlink#;
    unlink $f;
}
PERL
);

for my $case (@scanner_cases) {
    my ($name, $function, $count, $source) = @$case;
    my %expected = $count ? ("fixture.pl $function unlink" => $count) : ();
    is_deeply(scan_fixture($source), \%expected, $name);
}

my $fixture = <<'PERL';
sub array_lengths {
    my $n = $#items; unlink $path;
    $n = $#{$ref}; rmdir $path;
    $n = $#$ref; rename $from, $to;
    $n = $#unlink; # rename $from, $to;
}
sub strings {
    my $s = 'rmdir\'#'; unlink $path; # rmdir $path;
    $s = "rename\"#"; unlink $path;
    $s = q{rmdir { unlink } #}; unlink $path;
    $s = qq(escaped \) rename #); unlink $path;
    $s = qw[rename unlink #]; unlink $path;
    $s = q#rmdir#; unlink $path;
    $s = q # rename
        {rmdir}; unlink $path;
    $s = "rename
        rmdir #"; unlink $path;
}
sub patterns {
    /rename\/#/; unlink $path;
    $s =~ /rmdir#/x; unlink $path;
    $s =~ m{rmdir{2}#}; unlink $path;
    $s =~ s/rename#\/rmdir/unlink#/g; unlink $path;
    $s =~ s{rmdir#}[rename\]#]g; unlink $path;
    $s =~ tr{rename#}{unlink#}; unlink $path;
    $s =~ y/rename#/unlink#/; unlink $path;
    my $re = qr<rmdir#>; unlink $path;
    my $ratio = 8. / 2 / 2; unlink $path;
    $ratio = $count++ / 2; unlink $path;
    $s //= 'rename'; unlink $path;
    $ratio = $table{m} / 2; unlink $path;
}
sub two_calls { unlink $path; unlink
    $other;
}
sub unlisted { my $n = $#ARGV; unlink $n; }
rmdir $path;
PERL
my $scanned = scan_fixture($fixture);
my %fixture_ledger = (
    'fixture.pl array_lengths unlink' => 1,
    'fixture.pl array_lengths rmdir' => 1,
    'fixture.pl array_lengths rename' => 1,
    'fixture.pl strings unlink' => 8,
    'fixture.pl patterns unlink' => 12,
    'fixture.pl two_calls unlink' => 2,
    'fixture.pl unlisted unlink' => 1,
    'fixture.pl top level rmdir' => 1,
);
is_deeply($scanned, \%fixture_ledger, 'scanner counts calls outside literals and comments by function');
delete $fixture_ledger{'fixture.pl unlisted unlink'};
$fixture_ledger{'fixture.pl two_calls unlink'}--;
is_deeply(ledger_differences($scanned, \%fixture_ledger), [
    'fixture.pl two_calls unlink: observed 2, listed 1',
    'Unlisted site: fixture.pl unlisted unlink',
], 'ledger identifies both a duplicate count and the named unlisted site');

write_fixture('LedgerFixture.pm', <<'PERL');
package LedgerFixture;
use strict;
use Exporter 'import';
our @EXPORT_OK = qw(external);
our $path;
BEGIN { rmdir $path if $path; }
sub external { unlink $path; }
1;
PERL
my $compiled = scan_fixture(<<'PERL');
use File::Basename qw(dirname);
use lib dirname(__FILE__);
use LedgerFixture qw(external);
use File::Path qw(remove_tree);

BEGIN { print "compiling\n"; CORE::unlink($path) if $path; }
UNITCHECK { CORE::rmdir $path if $path; }
CHECK { CORE::rename($from, $to) if $from; }
INIT { remove_tree $path; }
END { File::Path::remove_tree($path); die "END ran"; }
CORE::unlink $path;
my $top = sub { rmdir $path };
external();
die "program ran";

package Example;
sub DESTROY { CORE::unlink $_[0]->{path}; }
sub outer {
    BEGIN { rename($from, $to) if $from; }
    my $target = shift;
    return sub {
        my $nested = sub { CORE::rmdir($target); };
        my @removed = map { unlink $_ } @_;
        return sort { CORE::rename($a, $b) } @removed;
    };
}
sub direct {
    File::Path::remove_tree($_[0]);
    File::Path::remove_tree $_[0];
    &CORE::unlink($_[0]);
}
sub remove_tree { }
sub unrelated {
    my $callback = \&File::Path::remove_tree;
    $callback->($_[0]);
    $_[1]->remove_tree($_[0]);
    remove_tree($_[0]);
}
package main;
sub imported {
    remove_tree $path;
    remove_tree($path);
}
sub lexical_owner {
    my sub local_cleanup { unlink $path; }
    return \&local_cleanup;
}
PERL
is_deeply($compiled, {
    'fixture.pl top level unlink' => 2,
    'fixture.pl top level rmdir' => 2,
    'fixture.pl top level rename' => 1,
    'fixture.pl top level remove_tree' => 2,
    'fixture.pl DESTROY unlink' => 1,
    'fixture.pl outer unlink' => 1,
    'fixture.pl outer rmdir' => 1,
    'fixture.pl outer rename' => 2,
    'fixture.pl direct remove_tree' => 2,
    'fixture.pl direct unlink' => 1,
    'fixture.pl imported remove_tree' => 2,
    'fixture.pl local_cleanup unlink' => 1,
}, 'scanner covers the program, phase blocks, subs, closures and direct call forms in this file')
    or diag explain $compiled;

for my $failure (
    ['invalid.pl', 'sub {', qr/removal scan failed/],
    ['incomplete.pl', 'BEGIN { exit 0 }', qr/removal scan returned no complete result/],
) {
    my ($module, $source, $reason) = @$failure;
    eval { scan_removals($module, write_fixture($module, $source)); };
    like($@, qr/\A\Q$module\E: $reason/, "failed scan names $module");
}

my $ledger = 'docs/removal_ledger.md';
my @modules = qw(
    bin/stow_prepare.pl bin/legacy_links.pl bin/Envmaker/OverlayState.pm
    bin/migrate_names.pl bin/register_checkout.pl bin/Envmaker/TargetGuard.pm
);
my %listed = map { $_ => 1 } @modules;
my %expected;
open my $entries, '<', "$root/$ledger" or die "$ledger: $!";
while (my $line = <$entries>) {
    next unless $line =~ /^\|\s*`([^`]+)`\s*\|\s*`([^`]+)`\s*\|\s*`(unlink|rmdir|rename|remove_tree)`\s*\|\s*(active|removed)\s*\|/;
    my ($module, $function, $operation, $status) = ($1, $2, $3, $4);
    die "Unknown removal ledger module: $module\n" unless $listed{$module};
    next if $status eq 'removed';
    my $site = "$module $function $operation";
    $expected{$site}++;
}
close $entries or die "$ledger: $!";

my %observed;
for my $module (@modules) {
    my $sites = scan_removals($module, "$root/$module");
    @observed{keys %$sites} = values %$sites;
}

my $differences = ledger_differences(\%observed, \%expected);
ok(!@$differences, 'direct pathname removals match the active ledger')
    or diag(join "\n", @$differences);
done_testing;
