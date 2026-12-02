#!/usr/bin/env perl
use strict;
use warnings;
use Cwd qw(abs_path);
use File::Basename ();
use lib File::Basename::dirname(__FILE__);
use Envmaker::OverlayState;
use Envmaker::StowRuntime qw(load_stow);
my ($exe, $version, @arguments) = @ARGV;
@ARGV = @arguments;
my $usage = "Usage: envmaker.sh recover inspect|resume|restore\n"
    . "       envmaker.sh [--dry-run] recover rebind-device OLD_DEVICE FILESYSTEM_UUID\n";
if (@ARGV == 1 && $ARGV[0] =~ /^--?h(?:elp)?$/) {
    print $usage, "Uses HOME and XDG_STATE_HOME only; no source discovery. inspect is read-only.\n";
    exit 0;
}
(@ARGV == 1 && $ARGV[0] =~ /\A(?:inspect|resume|restore)\z/) ||
    (@ARGV == 4 && $ARGV[0] eq 'rebind-device' && $ARGV[1] =~ /\A[01]\z/)
    or die $usage;
my $action = $ARGV[0];
my $home = abs_path($ENV{HOME});
defined $home && -d $home or Envmaker::TargetGuard::fail('HOME must resolve to an existing directory');
my $state_home = $ENV{XDG_STATE_HOME} || "$ENV{HOME}/.local/state";
my $has_old = grep { -e $_ || -l $_ } ("$state_home/dotfiletracker", "$home/.dotfiletracker-lock", "$home/.dotfiletracker-owner.json");
my $has_new = grep { -e $_ || -l $_ } ("$state_home/envmaker", "$home/.envmaker-lock", "$home/.envmaker-owner.json");
if ($has_old && $has_new) {
    Envmaker::TargetGuard::fail('Conflicting legacy dotfiletracker and new envmaker state paths exist; resolve the conflict before recovery');
}
my $legacy_names = ($has_old && !$has_new) ? 1 : 0;
if ($action eq 'rebind-device') {
    my (undef, $preview, $device, $uuid) = @ARGV;
    my $state = Envmaker::OverlayState->new(mode => $preview ? 'inspect' : 'recovery', legacy_names => $legacy_names);
    print Envmaker::TargetGuard::json()->encode($state->rebind_device($device, $uuid, $preview)), "\n";
} elsif ($action ne 'inspect') {
    # Re-exec through the same configured interpreter used by apply/transition.
    # The helper is loaded from a fixed repository path, never from state JSON.
    my $runtime = load_stow($exe, $version);
    my $state = Envmaker::OverlayState->new(mode => 'recovery', runtime => $runtime, legacy_names => $legacy_names);
    print Envmaker::TargetGuard::json()->encode($state->recover($action)), "\n";
} else {
    my $state = Envmaker::OverlayState->new(mode => 'inspect', legacy_names => $legacy_names);
    print Envmaker::TargetGuard::json()->encode($state->recover($action)), "\n";
}
