#!/usr/bin/env perl
use strict;
use warnings;
use Cwd qw(abs_path);
use Errno qw(ENOENT);
use Fcntl qw(:mode);
use File::Basename qw(dirname);
use File::Path qw(make_path remove_tree);
use IO::Handle;
use lib File::Basename::dirname(__FILE__);
use Envmaker::OverlayState;
use Envmaker::StowRuntime qw(load_stow);
use Envmaker::TargetGuard;

sub fail { Envmaker::TargetGuard::fail($_[0]); }

sub usage {
    return <<'EOF';
Usage: migrate_names.pl STOW_EXEC VERSION --preview 0|1 --reapply-mode legacy|stack|none
           [--config-error TEXT] [--report FILE]
Internal envmaker helper for `envmaker.sh migrate-names`.
EOF
}

if (@ARGV == 1 && ($ARGV[0] eq '--help' || $ARGV[0] eq '-h')) {
    print usage();
    exit 0;
}

@ARGV >= 2 or die usage();
my ($stow_exec, $stow_version) = splice @ARGV, 0, 2;
my %opt = (preview => undef, 'reapply-mode' => 'none', 'config-error' => '', report => undef);
while (@ARGV) {
    my $arg = shift @ARGV;
    if ($arg =~ /^--(preview|reapply-mode|config-error|report)$/) {
        @ARGV or die usage();
        $opt{$1} = shift @ARGV;
    } else {
        die usage();
    }
}
defined $opt{preview} && $opt{preview} =~ /^[01]$/ or die usage();
$opt{'reapply-mode'} =~ /^(?:legacy|stack|none)$/ or die usage();
my $preview = $opt{preview} + 0;
my $reapply_mode = $opt{'reapply-mode'};

my $home = abs_path($ENV{HOME});
defined $home && -d $home or fail('HOME must resolve to an existing directory');

my $config_home = $ENV{XDG_CONFIG_HOME} || "$ENV{HOME}/.config";
my $state_home = $ENV{XDG_STATE_HOME} || "$ENV{HOME}/.local/state";
my $old_config = "$config_home/dotfiletracker/config";
my $new_config = "$config_home/envmaker/config";
my $old_state_raw = "$state_home/dotfiletracker";
my $new_state_raw = "$state_home/envmaker";
my $old_lock = "$home/.dotfiletracker-lock";
my $new_lock = "$home/.envmaker-lock";
my $old_owner = "$home/.dotfiletracker-owner.json";
my $new_owner = "$home/.envmaker-owner.json";

my @found_old = Envmaker::TargetGuard::existing_legacy_paths($home);
if (!@found_old) {
    print "No legacy dotfiletracker paths found; nothing to migrate.\n";
    if (defined $opt{report}) {
        open my $rfh, '>', $opt{report} or fail("Cannot write report $opt{report}: $!");
        print {$rfh} "migrated=0\nreapply=0\n";
        close $rfh or fail("Cannot close report $opt{report}: $!");
    }
    exit 0;
}

if (-l $old_state_raw || (-e $old_state_raw && !-d $old_state_raw)) {
    fail("Unsafe legacy state path (expected a real directory): $old_state_raw");
}

# Step 1: acquire the legacy target lock exclusively (shared in preview).
my $guard = Envmaker::TargetGuard->new(
    mode => 'migrate-names',
    legacy_names => 1,
    preview => $preview,
);

my $old_state = $guard->{state};
my $old_config_dir = dirname($old_config);
my $new_config_dir = dirname($new_config);

sub entry_stat {
    my ($path) = @_;
    my @stat = lstat $path;
    @stat || $! == ENOENT or fail("Cannot inspect $path: $!");
    return @stat;
}

sub check_config_directory {
    my @entry = entry_stat($new_config_dir);
    !@entry || S_ISDIR($entry[2])
        or fail("Unsafe new config directory (expected a real directory): $new_config_dir");
}

sub check_config_move_destination {
    check_config_directory();
    my @destination = entry_stat($new_config);
    !@destination or fail("Conflicting new configuration file exists: $new_config");
    my $parent = $new_config_dir;
    while (!entry_stat($parent)) {
        my $ancestor = dirname($parent);
        $ancestor ne $parent or fail("Cannot resolve a parent directory for $new_config");
        $parent = $ancestor;
    }
    -d $parent && -w $parent && -x $parent
        or fail("Cannot install $new_config: destination directory or nearest existing parent is not a writable, searchable directory: $parent");
}

sub changed {
    my ($path) = @_;
    return "Migration input changed: $path. Reconcile before retrying. Earlier stack teardown may already have run";
}

sub recheck_config_move_destination {
    eval { check_config_move_destination(); 1 } or fail(changed($new_config) . ": $@");
}

sub check_legacy_state_removal {
    my @entry = entry_stat($old_state_raw);
    return \@entry unless @entry;
    S_ISDIR($entry[2])
        or fail("Unsafe legacy state path before removal: $old_state_raw");
    my $canonical_old = abs_path($old_state_raw);
    defined $canonical_old && $canonical_old eq $old_state
        or fail("Legacy state path changed before removal: $old_state_raw");
    @entry = entry_stat($canonical_old);
    @entry && S_ISDIR($entry[2]) && $entry[4] == $< && $canonical_old ne '/' && $canonical_old ne $home
        or fail("Refusing to remove legacy state path $canonical_old");
    return \@entry;
}

sub check_config_before_unlink {
    my ($plan) = @_;
    Envmaker::TargetGuard::require_file_snapshot($new_config, $plan->{new_config}, changed($new_config));
    my @old_dir = stat $old_config_dir;
    my @new_dir = stat $new_config_dir;
    Envmaker::TargetGuard::same_entry($plan->{old_dir}, \@old_dir, 0, 1)
        or fail(changed($old_config_dir));
    Envmaker::TargetGuard::same_entry($plan->{new_dir}, \@new_dir, 0, 1)
        or fail(changed($new_config_dir));
    Envmaker::TargetGuard::require_file_snapshot($old_config, $plan->{old_config}, changed($old_config));
}

sub check_old_config_dir {
    my ($plan) = @_;
    my @current = entry_stat($old_config_dir);
    Envmaker::TargetGuard::same_entry($plan->{old_dir_entry}, \@current)
        or fail(changed($old_config_dir));
    return S_ISDIR($current[2]);
}

# Steps 2 and 3: inspect the same inputs under either lock before publishing
# ownership or starting the legacy stack teardown.
sub preflight {
    if ($guard->{record}{intent} || -e "$old_state/pending.json" || -l "$old_state/pending.json") {
        fail("Unfinished legacy operation in $old_state; run envmaker.sh recover inspect, then recover resume or recover restore before migrate-names");
    }
    if (-e $new_lock || -l $new_lock) {
        fail("Conflicting new lock exists: $new_lock");
    }
    if (-e $new_owner || -l $new_owner) {
        fail("Conflicting new ownership record exists: $new_owner");
    }
    if (-e $new_state_raw || -l $new_state_raw) {
        fail("Conflicting new state path exists: $new_state_raw");
    }
    my %plan = (config_action => 'none', old_state => check_legacy_state_removal());
    if (-e $old_config || -l $old_config) {
        $plan{old_config} = Envmaker::TargetGuard::file_snapshot($old_config)
            or fail(changed($old_config));
        $plan{old_dir_entry} = [entry_stat($old_config_dir)];
        my @old_dir = stat $old_config_dir or fail("Cannot stat $old_config_dir: $!");
        $plan{old_dir} = \@old_dir;
        if (lstat $new_config) {
            $plan{new_config} = Envmaker::TargetGuard::file_snapshot($new_config)
                or fail(changed($new_config));
            $plan{old_config}{bytes} eq $plan{new_config}{bytes}
                or fail("Conflicting configuration files: $old_config and $new_config have different content");
            my @new_dir = stat $new_config_dir or fail("Cannot stat $new_config_dir: $!");
            $plan{new_dir} = \@new_dir;
            ($old_dir[0] != $new_dir[0] || $old_dir[1] != $new_dir[1])
                or fail("Conflicting configuration paths: $old_config and $new_config name the same directory entry");
            $plan{config_action} = 'remove_duplicate_old';
        } else {
            check_config_move_destination();
            $plan{config_action} = 'move';
        }
        -w $old_config_dir && -x $old_config_dir
            or fail("Cannot remove $old_config: legacy config directory must be writable and searchable: $old_config_dir");
    }

    fail($opt{'config-error'}) if length $opt{'config-error'};

    my $applied = -d $old_state ? Envmaker::TargetGuard::read_json("$old_state/applied.json") : undef;
    if ($applied && $applied->{generation}) {
        $reapply_mode ne 'none'
            or fail('Active legacy stack generation requires configuration or --source/--dotfiles-dir to reapply after migration');
        $plan{runtime} = load_stow($stow_exec, $stow_version);
        my $overlay = Envmaker::OverlayState->new(
            mode => 'inspect',
            guard => $guard,
            legacy_names => 1,
        );
        $plan{delete_preview} = $overlay->preview_delete;
    }
    return \%plan;
}

my $plan = eval { preflight() };
if (!$plan) {
    my $error = $@;
    if ($guard->{created_lock} && !-e $old_owner && !-l $old_owner) {
        eval { $guard->remove_for_migration; };
    }
    local $! = 0;
    die $error;
}
my ($config_action, $delete_preview) = @{$plan}{qw(config_action delete_preview)};
my $will_reapply = ($reapply_mode eq 'stack' || $reapply_mode eq 'legacy') ? 1 : 0;

if ($preview) {
    print "Migration plan (dry-run; no changes made):\n";
    if ($delete_preview) {
        my $count = scalar @{$delete_preview->{targets}};
        print "  - Would remove $count stack-managed link(s) from $old_state (generation $delete_preview->{generation}).\n";
    } else {
        print "  - No active legacy stack generation to unlink.\n";
    }
    if ($config_action eq 'move') {
        print "  - Would move configuration from $old_config to $new_config.\n";
    } elsif ($config_action eq 'remove_duplicate_old') {
        print "  - Would remove duplicate legacy configuration $old_config (matches $new_config).\n";
    }
    if (-e $old_state_raw || -l $old_state_raw) {
        print "  - Would remove legacy state directory $old_state_raw.\n";
    }
    if (-e $old_owner || -l $old_owner) {
        print "  - Would remove legacy ownership record $old_owner.\n";
    }
    if (-e $old_lock || -l $old_lock) {
        print "  - Would remove legacy target lock $old_lock.\n";
    }
    if ($will_reapply) {
        print "  - Would reapply dotfiles under envmaker names (execstow stow, mode: $reapply_mode).\n";
    } else {
        print "  - No configuration or override supplied; no links would be reapplied.\n";
    }
    if (defined $opt{report}) {
        open my $rfh, '>', $opt{report} or fail("Cannot write report $opt{report}: $!");
        print {$rfh} "migrated=0\nreapply=$will_reapply\n";
        close $rfh or fail("Cannot close report $opt{report}: $!");
    }
    exit 0;
}

# Step 4: remove links owned by the old stack generation (legacy links point directly into the dotfiles repo).
if ($delete_preview) {
    my $count = scalar @{$delete_preview->{targets}};
    print "Removing $count legacy stack-managed link(s) from $old_state (generation $delete_preview->{generation})...\n";
    my $overlay = Envmaker::OverlayState->new(
        mode => 'stack',
        runtime => $plan->{runtime},
        guard => $guard,
        legacy_names => 1,
    );
    $overlay->delete_applied(1);
}

# Step 5a: move config file (or remove identical duplicate).
if ($config_action eq 'move') {
    Envmaker::TargetGuard::require_file_snapshot($new_config, undef, changed($new_config));
    recheck_config_move_destination();
    if (!-d $new_config_dir) {
        make_path($new_config_dir);
        recheck_config_move_destination();
    }
    my @new_dir = entry_stat($new_config_dir);
    @new_dir && S_ISDIR($new_dir[2]) or fail(changed($new_config_dir));
    $plan->{new_dir} = \@new_dir;
    $plan->{new_config} = Envmaker::TargetGuard::publish_staged_file(
        '.config.XXXXXX', $new_config_dir, $new_config, sub {
            my ($tfh, $tmp_config) = @_;
            my $data = $plan->{old_config}{bytes};
            binmode $tfh;
            print {$tfh} $data or fail("Cannot write $tmp_config: $!");
            $tfh->flush && $tfh->sync or fail("Cannot sync $tmp_config: $!");
            chmod S_IMODE($plan->{old_config}{stat}[2]), $tfh or fail("Cannot set mode on $tmp_config: $!");
            my @staged = stat $tfh or fail("Cannot stat $tmp_config: $!");
            close $tfh or fail("Cannot close $tmp_config: $!");
            my @current_dir = entry_stat($new_config_dir);
            Envmaker::TargetGuard::same_entry(\@new_dir, \@current_dir) or fail(changed($new_config_dir));
            Envmaker::TargetGuard::require_file_snapshot($old_config, $plan->{old_config}, changed($old_config));
            Envmaker::TargetGuard::require_file_snapshot($new_config, undef, changed($new_config));
            return { stat => \@staged, bytes => $data };
        }, sub { "Cannot install $new_config: $!" });
    check_config_before_unlink($plan);
    unlink $old_config or fail("Cannot remove legacy config $old_config: $!");
    rmdir $old_config_dir if check_old_config_dir($plan);
    print "Moved configuration to $new_config.\n";
} elsif ($config_action eq 'remove_duplicate_old') {
    check_config_before_unlink($plan);
    unlink $old_config or fail("Cannot remove duplicate legacy config $old_config: $!");
    rmdir $old_config_dir if check_old_config_dir($plan);
    print "Removed duplicate legacy configuration $old_config.\n";
}

# Step 5b: clear owner_state before deleting the old state directory so any
# interruption between directory removal and lock removal stays rerunnable.
$guard->clear_owner_state;

# Step 5c: remove old state directory.
my $current_state = eval { check_legacy_state_removal() };
fail(changed($old_state_raw) . ": $@") if $@;
if (@{$plan->{old_state}} || @$current_state) {
    Envmaker::TargetGuard::same_entry($plan->{old_state}, $current_state)
        or fail(changed($old_state_raw));
    remove_tree($old_state, { safe => 1, error => \my $err });
    if (@$err) {
        my $detail = join('; ', map { my ($p, $m) = %$_; "$p: $m" } @$err);
        fail("Cannot remove legacy state directory $old_state: $detail");
    }
    print "Removed legacy state directory $old_state.\n";
}

# Step 5d: remove old owner record and old lock LAST while still holding the exclusive lock.
$guard->remove_for_migration;
print "Removed legacy lock and ownership metadata.\n";

if (defined $opt{report}) {
    open my $rfh, '>', $opt{report} or fail("Cannot write report $opt{report}: $!");
    print {$rfh} "migrated=1\nreapply=$will_reapply\n";
    close $rfh or fail("Cannot close report $opt{report}: $!");
}
exit 0;
