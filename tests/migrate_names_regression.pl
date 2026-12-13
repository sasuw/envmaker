#!/usr/bin/env perl
use strict;
use warnings;
use Cwd qw(abs_path getcwd);
use File::Basename qw(dirname);
use File::Path qw(make_path remove_tree);
use JSON::PP;
use POSIX ();
use Test::More;
use lib dirname(dirname(abs_path(__FILE__))) . '/bin';
use Envmaker::OverlayPlanner;
use Envmaker::OverlayState;
use Envmaker::StowRuntime qw(load_stow);
use Envmaker::TargetGuard;

use lib dirname(abs_path(__FILE__));
use FixtureLifecycle;

my $repo = dirname(dirname(abs_path(__FILE__)));
my $root = FixtureLifecycle::suite_root('envmaker-migrate-names.', $^X, abs_path(__FILE__), @ARGV);
my $serial = 0;
my $version = $ENV{STOW_VERSION} || '2.4.1';
my $stow_exec = "/opt/stow-$version/bin/stow";
open my $binary, '<', $stow_exec or die "Cannot open $stow_exec: $!";
my $shebang = <$binary>;
close $binary;
chomp $shebang;
$shebang =~ s/^#!//;
my $perl = $shebang eq '/usr/bin/env perl' ? $^X : $shebang;
my $cached_runtime;

sub stow_runtime {
    $cached_runtime ||= load_stow($stow_exec, $version);
    return $cached_runtime;
}

sub write_file {
    my ($file, $bytes) = @_;
    make_path(dirname($file));
    open my $fh, '>', $file or die "$file: $!";
    binmode $fh;
    print {$fh} $bytes;
    close $fh or die "$file: $!";
}

sub read_file {
    open my $fh, '<', $_[0] or die "$_[0]: $!";
    binmode $fh;
    return do { local $/; <$fh> };
}

sub fixture {
    my (%opts) = @_;
    my $base = "$root/" . ++$serial;
    my $home = "$base/home";
    my $config_home = $opts{custom_xdg} ? "$base/custom-xdg-config" : "$home/.config";
    my $state_home = $opts{custom_xdg} ? "$base/custom-xdg-state" : "$home/.local/state";
    make_path($home, "$base/generic/parts", "$base/personal/parts", "$base/caller");
    my %env = (
        %ENV,
        HOME => $home,
        XDG_STATE_HOME => $state_home,
        XDG_DATA_HOME => "$home/.local/share",
        XDG_CACHE_HOME => "$home/.cache",
        TERM => 'dumb',
        GIT_CONFIG_NOSYSTEM => 1,
        GIT_CONFIG_GLOBAL => '/dev/null',
    );
    if ($opts{unset_xdg_config}) {
        delete $env{XDG_CONFIG_HOME};
    } else {
        $env{XDG_CONFIG_HOME} = $config_home;
    }
    delete @env{qw(BASH_ENV ENV DFT_GUARD_FD)};
    return {
        base => $base,
        home => $home,
        generic => "$base/generic",
        personal => "$base/personal",
        cwd => "$base/caller",
        config_home => $config_home,
        state_home => $state_home,
        old_config => "$config_home/dotfiletracker/config",
        new_config => "$config_home/envmaker/config",
        old_state => "$state_home/dotfiletracker",
        new_state => "$state_home/envmaker",
        old_lock => "$home/.dotfiletracker-lock",
        new_lock => "$home/.envmaker-lock",
        old_owner => "$home/.dotfiletracker-owner.json",
        new_owner => "$home/.envmaker-owner.json",
        env => \%env,
    };
}

sub run_cmd {
    my ($f, @command) = @_;
    local %ENV = %{$f->{env}};
    my $old_cwd = getcwd();
    chdir $f->{cwd} or die $!;
    my @result = Envmaker::OverlayPlanner::capture(@command);
    chdir $old_cwd or die $!;
    return @result;
}

sub envmaker {
    my ($f, @args) = @_;
    return run_cmd($f, 'bash', "$repo/envmaker.sh", @args);
}

# Like run_cmd, but returns the exact exit status from waitpid (capture only
# reports success or failure). Output goes through files in the fixture.
sub run_status {
    my ($f, @command) = @_;
    my $out_file = "$f->{base}/status.out";
    my $err_file = "$f->{base}/status.err";
    my $pid = fork();
    defined $pid or die "fork: $!";
    if (!$pid) {
        %ENV = %{$f->{env}};
        chdir $f->{cwd} or POSIX::_exit(126);
        open STDIN, '<', '/dev/null' or POSIX::_exit(126);
        open STDOUT, '>', $out_file or POSIX::_exit(126);
        open STDERR, '>', $err_file or POSIX::_exit(126);
        exec { $command[0] } @command or POSIX::_exit(127);
    }
    waitpid($pid, 0) == $pid or die "waitpid: $!";
    my $wait = $?;
    my $status = ($wait & 127) ? 128 + ($wait & 127) : $wait >> 8;
    my ($out, $err) = (scalar read_file($out_file), scalar read_file($err_file));
    ($out, $err) = map { defined $_ ? $_ : '' } $out, $err;
    unlink $out_file, $err_file;
    return ($status, $out, $err, $wait);
}

case_test('failed config staging preserves legacy bytes and removes only its own file', sub {
    for my $fault (qw(write sync rename TERM)) {
        my $f = fixture();
        my $config = "dotfiles_dir=$f->{generic}\n# preserve these bytes\n";
        my $dir = dirname($f->{new_config});
        my $sentinel = "$dir/.config.sentinel";
        my $temporary_dir = "$f->{base}/tmp";
        write_file($f->{old_config}, $config);
        write_file($sentinel, "unrelated staging name\n");
        write_file("$temporary_dir/sentinel", "unrelated temporary file\n");
        local $f->{env}{TMPDIR} = $temporary_dir;
        local $f->{env}{LC_ALL} = 'C';
        local $f->{env}{STAGING_FAULT} = $fault;
        local $f->{env}{STAGING_DESTINATION} = $f->{new_config};
        my (undef, undef, $err, $wait) = run_status($f, $perl, "-I$repo/bin", "-I$repo/tests",
            '-MStagingFault', "$repo/bin/migrate_names.pl", $stow_exec, $version,
            '--preview', 0, '--reapply-mode', 'none');

        if ($fault eq 'TERM') {
            is($wait, POSIX::SIGTERM(), "$fault: raw wait status reports the original signal");
            is($err, "Signal at staged rename\n", "$fault: signal delivered before rename");
        } elsif ($fault eq 'rename') {
            is($wait, 21 << 8, "$fault: original errno-derived exit status");
            is($err, "envmaker: Cannot install $f->{new_config}: Is a directory\n", "$fault: original diagnostic");
            ok(-d $f->{new_config}, "$fault: post-preflight rename obstruction survives");
        } else {
            is($wait, 5 << 8, "$fault: original errno-derived exit status");
            like($err, qr{\Aenvmaker: Cannot $fault \Q$dir/.config.\E[^\n]+: Input/output error\n\z},
                "$fault: original diagnostic");
        }
        is(-f $f->{old_config} ? read_file($f->{old_config}) : undef, $config,
            "$fault: legacy config is byte-identical");
        ok(!-f $f->{new_config} && !-l $f->{new_config}, "$fault: no new config published");
        opendir my $stage, $dir or die $!;
        is_deeply([grep { /^\.config\./ } readdir $stage], ['.config.sentinel'],
            "$fault: only the unrelated staging name remains");
        closedir $stage or die $!;
        opendir my $tmp, $temporary_dir or die $!;
        is_deeply([grep { !/^\.\.?$/ } readdir $tmp], ['sentinel'], "$fault: TMPDIR has no leftovers");
        closedir $tmp or die $!;
        is(read_file($sentinel), "unrelated staging name\n", "$fault: staging sentinel unchanged");
        is(read_file("$temporary_dir/sentinel"), "unrelated temporary file\n", "$fault: TMPDIR sentinel unchanged");
    }
});

my $reapply_hint = qr/^envmaker\.sh: migrate-names finished the name migration, but the final reapply failed/m;

# Build an actual legacy-named stack installation (state under .../dotfiletracker,
# lock ~/.dotfiletracker-lock, owner ~/.dotfiletracker-owner.json, links pointing
# into .../dotfiletracker/stow/generation_...).
sub apply_legacy_stack {
    my ($f, $inject) = @_;
    local %ENV = %{$f->{env}};
    my $runtime = stow_runtime();
    my $state = Envmaker::OverlayState->new(
        mode => 'stack',
        runtime => $runtime,
        source_roots => [$f->{generic}, $f->{personal}],
        legacy_names => 1,
        inject => $inject || sub {},
    );
    my $discover = sub {
        my @sources = (
            { id => 'generic', root => abs_path($f->{generic}) },
            { id => 'personal', root => abs_path($f->{personal}) },
        );
        my @packages;
        for my $src (@sources) {
            my $common = "$src->{root}/common";
            next unless -d $common;
            opendir my $dh, $common or die $!;
            for my $pkg (sort grep { $_ ne '.' && $_ ne '..' } readdir $dh) {
                next unless -d "$common/$pkg";
                push @packages, { id => $src->{id}, path => "$common/$pkg" };
            }
            closedir $dh;
        }
        return Envmaker::OverlayPlanner::build_plan(\@sources, \@packages, $runtime);
    };
    return eval { $state->apply($discover, 'stow') };
}

sub case_test {
    my ($name, $callback) = @_;
    return if @ARGV && !grep { $_ eq $name } @ARGV;
    subtest($name, $callback);
}

case_test 'config path honors unset XDG_CONFIG_HOME and custom XDG_CONFIG_HOME outside HOME' => sub {
    for my $variant (qw(default-unset custom-outside-home)) {
        my $f = fixture(
            unset_xdg_config => ($variant eq 'default-unset' ? 1 : 0),
            custom_xdg => ($variant eq 'custom-outside-home' ? 1 : 0),
        );
        write_file("$f->{generic}/common/pkg/.cfgtest", "value-$variant\n");
        write_file($f->{new_config}, "dotfiles_dir=$f->{generic}\n");
        my ($ok, $out, $err) = envmaker($f, 'listdirs');
        ok($ok, "$variant: listdirs reads envmaker/config") or diag($err, $out);
        like($out, qr/\Q$f->{generic}\E\/common/, "$variant: finds configured dotfiles dir");
        my ($stowed, $sout, $serr) = envmaker($f, '--yes', 'execstow', 'stow');
        ok($stowed, "$variant: execstow stow succeeds") or diag($serr, $sout);
        is(read_file("$f->{home}/.cfgtest"), "value-$variant\n", "$variant: target linked");
        ok(-f $f->{new_lock} && -f $f->{new_owner}, "$variant: creates new envmaker lock and owner");
        ok(!-e $f->{old_lock} && !-e $f->{old_owner}, "$variant: does not create old dotfiletracker lock/owner");
    }
};

case_test 'normal commands and utilities refuse while any single legacy path exists' => sub {
    for my $kind (qw(config state lock owner)) {
        my $f = fixture();
        write_file("$f->{generic}/common/pkg/.setting", "generic\n");
        write_file("$f->{generic}/common/pkg/script.sh", "function keep { :; }\n");
        make_path("$f->{generic}/parts/application");
        if ($kind eq 'config') {
            write_file($f->{old_config}, "dotfiles_dir=$f->{generic}\n");
        } elsif ($kind eq 'state') {
            make_path($f->{old_state});
            chmod 0700, $f->{old_state} or die $!;
            write_file($f->{new_config}, "dotfiles_dir=$f->{generic}\n");
        } elsif ($kind eq 'lock') {
            write_file($f->{old_lock}, '');
            chmod 0600, $f->{old_lock} or die $!;
            write_file($f->{new_config}, "dotfiles_dir=$f->{generic}\n");
        } else {
            write_file($f->{old_owner}, "{}\n");
            write_file($f->{new_config}, "dotfiles_dir=$f->{generic}\n");
        }
        my @commands = (
            ['bash', "$repo/envmaker.sh", 'listdirs'],
            ['bash', "$repo/envmaker.sh", '--dotfiles-dir', $f->{generic}, 'listdirs'],
            ['bash', "$repo/envmaker.sh", '--source', "generic=$f->{generic}", 'plan'],
            ['bash', "$repo/envmaker.sh", '--yes', 'execstow', 'restow'],
            ['bash', "$repo/envmaker.sh", 'ls'],
            ['bash', "$repo/envmaker.sh", '--yes', 'del'],
            ['bash', "$repo/util/remove_function_keyword.sh", "$f->{generic}/common/pkg/script.sh"],
            ['bash', "$repo/util/convert_aliases_to_functions.sh", "$f->{generic}/common/pkg/script.sh"],
        );
        for my $cmd (@commands) {
            my ($ok, $out, $err) = run_cmd($f, @$cmd);
            ok(!$ok, "$kind blocks @$cmd[1..$#$cmd]");
            like($err, qr/migrate-names/, "$kind refusal names migrate-names");
        }
        ok(!-e $f->{new_lock} && !-e $f->{new_owner} && !-e $f->{new_state},
            "$kind refusal creates no new lock, owner, or state");
        # Direct Perl TargetGuard also refuses when legacy_names is unset.
        {
            local %ENV = %{$f->{env}};
            eval { Envmaker::TargetGuard->new(mode => 'legacy'); };
            like($@, qr/migrate-names/, "$kind blocks direct TargetGuard");
        }
        # init PATH remains independent.
        my ($init_ok, undef, $init_err) = envmaker($f, 'init', "$f->{base}/fresh-repo");
        ok($init_ok, "$kind does not block init PATH") or diag($init_err);
    }
};

case_test 'migrate-names migrates a legacy installation (default and custom XDG, dry-run and real)' => sub {
    for my $variant (qw(default-unset custom-outside-home)) {
        my $f = fixture(
            unset_xdg_config => ($variant eq 'default-unset' ? 1 : 0),
            custom_xdg => ($variant eq 'custom-outside-home' ? 1 : 0),
        );
        write_file("$f->{generic}/common/pkg/.legacyrc", "legacy-$variant\n");
        write_file($f->{old_config}, "dotfiles_dir=$f->{generic}\n");
        # Create legacy stowed link and legacy lock/owner metadata.
        my ($stowed, undef, $serr) = run_cmd($f, $stow_exec, '--dir', "$f->{generic}/common", '--target', $f->{home}, '--no-folding', 'pkg');
        ok($stowed, "$variant: legacy stow fixture created") or diag($serr);
        {
            local %ENV = %{$f->{env}};
            my $g = Envmaker::TargetGuard->new(mode => 'legacy', legacy_names => 1);
            $g->finish;
        }
        ok(-f $f->{old_lock} && -f $f->{old_owner}, "$variant: legacy lock/owner present");

        # Dry-run previews without modifying anything.
        my ($dry_ok, $dry_out, $dry_err) = envmaker($f, '--dry-run', 'migrate-names');
        ok($dry_ok, "$variant: --dry-run migrate-names succeeds") or diag($dry_err, $dry_out);
        like($dry_out, qr/Would move configuration/, "$variant: dry-run mentions config move");
        like($dry_out, qr/Would remove legacy target lock/, "$variant: dry-run mentions lock removal");
        ok(-f $f->{old_config} && !-e $f->{new_config}, "$variant: dry-run leaves config unmoved");
        ok(-f $f->{old_lock} && !-e $f->{new_lock}, "$variant: dry-run leaves locks untouched");

        # Real migration moves config, removes old metadata, reapplies under new names.
        my ($mig_ok, $mig_out, $mig_err) = envmaker($f, '--yes', 'migrate-names');
        ok($mig_ok, "$variant: migrate-names succeeds") or diag($mig_err, $mig_out);
        ok(!-e $f->{old_config} && !-e dirname($f->{old_config}), "$variant: old config and empty dir removed");
        ok(!-e $f->{old_lock} && !-e $f->{old_owner} && !-e $f->{old_state}, "$variant: old lock/owner/state removed");
        ok(-f $f->{new_config}, "$variant: new config installed");
        is(read_file($f->{new_config}), qq{dotfiles_dir=$f->{generic}\nenvmaker.checkout="$repo"\n},
            "$variant: source preserved and checkout registered by the reapply");
        ok(-f $f->{new_lock} && -f $f->{new_owner}, "$variant: new lock and owner created");
        ok(-l "$f->{home}/.legacyrc" && read_file("$f->{home}/.legacyrc") eq "legacy-$variant\n",
            "$variant: legacy link intact after migration");

        # Normal commands now work cleanly.
        my ($ls_ok, $ls_out, $ls_err) = envmaker($f, 'ls');
        ok($ls_ok && $ls_out =~ /\.legacyrc/, "$variant: ls works after migration") or diag($ls_err);

        # Rerunning migrate-names is a safe no-op.
        my ($rerun_ok, $rerun_out, $rerun_err) = envmaker($f, '--yes', 'migrate-names');
        ok($rerun_ok && $rerun_out =~ /nothing to migrate/, "$variant: rerun is a no-op") or diag($rerun_err);
        ok(!-e $f->{old_lock}, "$variant: no-op rerun does not recreate old lock");
    }
};

case_test 'migrate-names migrates an applied stack installation end-to-end' => sub {
    my $f = fixture();
    write_file("$f->{generic}/common/pkg/.setting", "generic\n");
    write_file("$f->{personal}/common/pkg/.setting", "personal\n");
    write_file("$f->{generic}/common/pkg/.local/bin/tool", "tool\n");
    write_file($f->{old_config}, "source.generic=$f->{generic}\nsource.personal=$f->{personal}\n");

    my $applied = apply_legacy_stack($f);
    ok($applied && $applied->{generation}, 'legacy stack generation applied') or diag($@);
    like(readlink("$f->{home}/.setting"), qr{\.local/state/dotfiletracker/stow/}, 'old link points into dotfiletracker state');
    like(readlink("$f->{home}/.local/bin/tool"), qr{\.local/state/dotfiletracker/stow/}, 'nested old link points into dotfiletracker state');
    make_path(dirname($f->{new_config}));

    # Dry-run previews stack link teardown and reapply without changing anything.
    my ($dry_ok, $dry_out, $dry_err) = envmaker($f, '--dry-run', 'migrate-names');
    ok($dry_ok, 'stack --dry-run migrate-names succeeds') or diag($dry_err, $dry_out);
    like($dry_out, qr/Would remove 2 stack-managed link\(s\)/, 'dry-run reports stack link count');
    like($dry_out, qr/mode: stack/, 'dry-run reports stack reapply');
    my ($dry_json_ok, $dry_json, $dry_json_err) = envmaker($f, '--json', '--dry-run', 'migrate-names');
    ok($dry_json_ok, 'stack name migration preview succeeds with --json') or diag($dry_json_err);
    my $preview = JSON::PP->new->utf8->decode($dry_json);
    ok($preview->{dry_run} && !$preview->{migrated} && $preview->{reapply},
        'name migration preview reports the planned reapply without claiming a migration');
    like(readlink("$f->{home}/.setting"), qr{\.local/state/dotfiletracker/stow/}, 'dry-run preserves old links');
    ok(!-e $f->{new_state} && !-e $f->{new_lock} && !-e $f->{new_config}, 'dry-run creates no new paths');

    # Real migration removes old stack links, moves config, removes old state/owner/lock, and reapplies.
    my ($mig_ok, $mig_out, $mig_err) = envmaker($f, '--json', '--verbose', '--yes', 'migrate-names');
    ok($mig_ok, 'stack migrate-names succeeds') or diag($mig_err, $mig_out);
    my $migration = JSON::PP->new->utf8->decode($mig_out);
    ok($migration->{migrated} && $migration->{reapply} && !$migration->{dry_run},
        'name migration and its child reapply produce one JSON result');
    like($mig_err, qr/Reapplying dotfiles under envmaker names/, 'child reapply progress goes to stderr');
    ok(!-e $f->{old_config} && !-e $f->{old_state} && !-e $f->{old_lock} && !-e $f->{old_owner},
        'all legacy paths removed');
    ok(-f $f->{new_config} && -d $f->{new_state} && -f $f->{new_lock} && -f $f->{new_owner},
        'all new envmaker paths created');
    is(read_file($f->{new_config}),
        qq{source.generic=$f->{generic}\nsource.personal=$f->{personal}\nenvmaker.checkout="$repo"\n},
        'stack sources preserved and checkout registered by the reapply');
    like(readlink("$f->{home}/.setting"), qr{\.local/state/envmaker/stow/generation_},
        'migrated link points into envmaker state');
    like(readlink("$f->{home}/.local/bin/tool"), qr{\.local/state/envmaker/stow/generation_},
        'migrated nested link points into envmaker state');
    is(read_file("$f->{home}/.setting"), "personal\n", 'migrated stack preserves winner precedence');

    my ($ls_ok, $ls_out, $ls_err) = envmaker($f, '--json', 'ls');
    ok($ls_ok, 'ls succeeds after stack migration') or diag($ls_err);
    my $listing = JSON::PP->new->utf8->decode($ls_out);
    is(scalar @{$listing->{targets}}, 2, 'ls lists both migrated targets');
    ok(!(grep { !$_->{owned} } @{$listing->{targets}}), 'all migrated targets are owned');

    my ($restow_ok, $restow_out, $restow_err) = envmaker($f, '--json', 'execstow', 'restow');
    ok($restow_ok && JSON::PP->new->utf8->decode($restow_out)->{noop}, 'subsequent restow is a clean no-op')
        or diag($restow_err, $restow_out);
};

case_test 'migrate-names removes an identical duplicate behind a symlinked config directory' => sub {
    my $f = fixture();
    my $config_dir = dirname($f->{new_config});
    my $redirect = "$f->{base}/redirect";
    my $target = "$f->{home}/.setting";
    my $config = qq{source.generic=$f->{generic}\nsource.personal=$f->{personal}\nenvmaker.checkout="$repo"\n};
    write_file("$f->{generic}/common/pkg/.setting", "generic\n");
    write_file("$f->{personal}/common/pkg/.setting", "personal\n");
    write_file($f->{old_config}, $config);
    write_file("$redirect/config", $config);
    symlink $redirect, $config_dir or die "$config_dir: $!";
    my @config_identity = (lstat "$redirect/config")[0, 1];
    ok(apply_legacy_stack($f), 'legacy stack applied') or die $@;
    my $old_link = readlink($target);

    subtest 'preview' => sub {
        my ($ok, $out, $err) = envmaker($f, '--dry-run', 'migrate-names');
        ok($ok, 'preview succeeds') or diag($err, $out);
        like($out, qr/Would remove duplicate legacy configuration/, 'preview selects duplicate removal');
        like($out, qr/mode: stack/, 'preview plans stack reapply');
        is(read_file($f->{old_config}), $config, 'legacy duplicate is intact');
        is(readlink($target), $old_link, 'legacy stack link is intact');
        ok(-d $f->{old_state} && -f $f->{old_lock} && -f $f->{old_owner}, 'legacy metadata is intact');
        ok(!-e $f->{new_state} && !-e $f->{new_lock} && !-e $f->{new_owner}, 'new metadata is absent');
        is(readlink($config_dir), $redirect, 'config directory symlink is intact');
        is(read_file("$redirect/config"), $config, 'destination bytes are intact');
    };

    subtest 'apply' => sub {
        my ($ok, $out, $err) = envmaker($f, '--yes', 'migrate-names');
        ok($ok, 'apply succeeds') or diag($err, $out);
        like($out, qr/Removed duplicate legacy configuration/, 'apply reports duplicate removal');
        ok(!-e $f->{old_config} && !-e $f->{old_state} && !-e $f->{old_lock} && !-e $f->{old_owner},
            'legacy duplicate and metadata removed');
        ok(-d $f->{new_state} && -f $f->{new_lock} && -f $f->{new_owner}, 'new state, lock and owner created');
        is(readlink($config_dir), $redirect, 'config directory symlink is intact');
        is_deeply([(lstat "$redirect/config")[0, 1]], \@config_identity, 'destination file was not replaced');
        is(read_file("$redirect/config"), $config, 'destination bytes are intact');
        like(readlink($target), qr{\.local/state/envmaker/stow/generation_}, 'stack links reapplied under envmaker state');
        is(read_file($target), "personal\n", 'reapplied stack preserves source precedence');
    };
};

case_test 'migrate-names preflight refuses unsafe config destinations and unavailable Stow' => sub {
    for my $kind (qw(directory-symlink dangling-symlink file unwritable unsearchable unwritable-parent missing-stow version-mismatch)) {
        my $f = fixture();
        my $target = "$f->{home}/.setting";
        my $receipt = "$f->{old_state}/applied.json";
        my $config_dir = dirname($f->{new_config});
        my $redirect = "$f->{base}/redirect";
        my ($permission_dir, $error_pattern);
        my $config = "source.generic=$f->{generic}\nsource.personal=$f->{personal}\n";
        write_file("$f->{generic}/common/pkg/.setting", "generic\n");
        write_file($f->{old_config}, $config);
        ok(apply_legacy_stack($f), "$kind: legacy stack applied") or die $@;
        my $link_text = readlink($target);
        defined $link_text or die "Missing legacy link $target: $!";
        my $receipt_bytes = read_file($receipt);
        my $owner_bytes = read_file($f->{old_owner});
        my @lock = (lstat $f->{old_lock})[0, 1];

        if ($kind eq 'directory-symlink' || $kind eq 'dangling-symlink') {
            make_path($redirect) if $kind eq 'directory-symlink';
            symlink $redirect, $config_dir or die "$config_dir: $!";
            $error_pattern = qr/Unsafe new config directory.*\Q$config_dir\E/;
        } elsif ($kind eq 'file') {
            write_file($config_dir, "occupied\n");
            $error_pattern = qr/Unsafe new config directory.*\Q$config_dir\E/;
        } elsif ($kind eq 'missing-stow') {
            $f->{env}{STOW_VERSION} = 'envmaker-test-unavailable-' . $$;
            my $missing = "/opt/stow-$f->{env}{STOW_VERSION}/bin/stow";
            !-e $missing && !-l $missing or die "Expected absent Stow path: $missing";
            $error_pattern = qr/Stow executable not found: \Q$missing\E/;
        } elsif ($kind eq 'version-mismatch') {
            $error_pattern = qr/Stow module version mismatch/;
        } else {
            $permission_dir = $kind eq 'unwritable-parent' ? $f->{config_home} : $config_dir;
            make_path($permission_dir);
            chmod($kind eq 'unsearchable' ? 0600 : 0500, $permission_dir) or die "$permission_dir: $!";
            if (-w $permission_dir && -x $permission_dir) {
                chmod 0700, $permission_dir or die "$permission_dir: $!";
                note("$kind: skipped because the test user can still write and search $permission_dir");
                next;
            }
            $error_pattern = qr/\Q$config_dir\E/;
        }

        my (@statuses, @errors);
        for my $preview (1, 0) {
            my @command = $kind eq 'version-mismatch'
                ? ($perl, "$repo/bin/migrate_names.pl", $stow_exec, 'synthetic-mismatch',
                    '--preview', $preview, '--reapply-mode', 'stack')
                : ('bash', "$repo/envmaker.sh", $preview ? '--dry-run' : '--yes', 'migrate-names');
            my ($status, $out, $err) = run_status($f, @command);
            push @statuses, $status;
            push @errors, $err;
            isnt($status, 0, "$kind: preview=$preview refuses");
            like($err, $error_pattern, "$kind: preview=$preview reports the refusal");
            unlike($out, qr/Migration plan|Removing .*legacy stack-managed/, "$kind: preview=$preview stops before planning or teardown");
            is(readlink($target), $link_text, "$kind: exact legacy link text preserved");
            is(read_file($f->{old_config}), $config, "$kind: legacy config bytes preserved");
            is(read_file($receipt), $receipt_bytes, "$kind: applied receipt bytes preserved");
            is(read_file($f->{old_owner}), $owner_bytes, "$kind: owner record bytes preserved");
            is_deeply([(lstat $f->{old_lock})[0, 1]], \@lock, "$kind: legacy lock inode preserved");
            ok(!-e $f->{new_lock} && !-e $f->{new_owner} && !-e $f->{new_state}, "$kind: no new metadata");
        }
        chmod 0700, $permission_dir or die "$permission_dir: $!" if defined $permission_dir;
        is($statuses[1], $statuses[0], "$kind: same refusal status");
        is($errors[1], $errors[0], "$kind: same refusal diagnostic");
        ok(!-e "$redirect/config" && !-l "$redirect/config", "$kind: nothing written through the config directory symlink");
        ok(!-e $f->{new_config} && !-l $f->{new_config}, "$kind: no new config written");
    }
};

case_test 'migrate-names refuses config paths that name the same directory entry' => sub {
    my $f = fixture();
    my $config_dir = dirname($f->{new_config});
    my $old_dir = dirname($f->{old_config});
    my $target = "$f->{home}/.setting";
    my $config = "source.generic=$f->{generic}\nsource.personal=$f->{personal}\n";
    write_file("$f->{generic}/common/pkg/.setting", "generic\n");
    write_file($f->{old_config}, $config);
    symlink $old_dir, $config_dir or die "$config_dir: $!";
    ok(apply_legacy_stack($f), 'legacy stack applied') or die $@;
    my $old_link = readlink($target);

    for my $flag ('--dry-run', '--yes') {
        my ($ok, $out, $err) = envmaker($f, $flag, 'migrate-names');
        ok(!$ok, "$flag refuses aliased config paths") or diag($out);
        like($err, qr/name the same directory entry/, "$flag explains the refusal");
        is(read_file($f->{old_config}), $config, "$flag preserves the shared config");
        is(readlink($config_dir), $old_dir, "$flag preserves the directory symlink");
        is(readlink($target), $old_link, "$flag preserves the legacy stack link");
        ok(-d $f->{old_state} && -f $f->{old_lock} && -f $f->{old_owner}, "$flag preserves legacy metadata");
    }
};

case_test 'migrate-names refuses pending journal and intent, while recover resolves them' => sub {
    for my $kind (qw(pending-file intent-only)) {
        for my $action (qw(resume restore)) {
            my $f = fixture();
            write_file("$f->{generic}/common/pkg/.setting", "old\n");
            write_file($f->{old_config}, "source.generic=$f->{generic}\nsource.personal=$f->{personal}\n");
            my $first = apply_legacy_stack($f);
            ok($first && $first->{generation}, "$kind/$action: initial legacy stack applied") or diag($@);

            write_file("$f->{personal}/common/pkg/.setting", "new\n");
            my $failpoint = $kind eq 'pending-file' ? 'after-stow' : 'journal';
            my $failed = apply_legacy_stack($f, sub {
                my ($phase) = @_;
                die "Injected $phase\n" if $phase eq $failpoint;
            });
            ok(!$failed, "$kind/$action: legacy operation interrupted at $failpoint");

            # Both dry-run and real migrate-names must refuse and point to recover.
            for my $flag ('--dry-run', '--yes') {
                my ($ok, $out, $err) = envmaker($f, $flag, 'migrate-names');
                ok(!$ok, "$kind/$action: migrate-names $flag refuses unfinished legacy operation");
                like($err, qr/recover/, "$kind/$action: refusal points to recover");
            }
            ok(-d $f->{old_state} && -f $f->{old_lock} && !-e $f->{new_state},
                "$kind/$action: refusal leaves legacy state untouched");

            # recover inspect and resume/restore work on the legacy state.
            my ($insp_ok, $insp_out, $insp_err) = envmaker($f, '--json', 'recover', 'inspect');
            ok($insp_ok && JSON::PP->new->utf8->decode($insp_out)->{phase}, "$kind/$action: recover inspect reads legacy operation")
                or diag($insp_err);
            my ($text_ok, $inspection) = envmaker($f, 'recover', 'inspect');
            ok($text_ok && $inspection =~ /^Pending operation .*\n.*\nPhase: /,
                "$kind/$action: recovery inspection defaults to a text checkpoint");
            my ($rec_ok, $rec_out, $rec_err) = envmaker($f, 'recover', $action);
            ok($rec_ok, "$kind/$action: recover $action succeeds on legacy state") or diag($rec_err, $rec_out);
            like($rec_out, qr/^(Resumed|Restored) the pending operation/, "$kind/$action: recovery reports its outcome");
            is(read_file("$f->{home}/.setting"), $action eq 'resume' ? "new\n" : "old\n",
                "$kind/$action: recovered expected generation");

            # Now migrate-names succeeds cleanly!
            my ($mig_ok, $mig_out, $mig_err) = envmaker($f, '--yes', 'migrate-names');
            ok($mig_ok, "$kind/$action: migrate-names succeeds after recovery") or diag($mig_err, $mig_out);
            ok(!-e $f->{old_state} && !-e $f->{old_lock} && -d $f->{new_state},
                "$kind/$action: migrated to envmaker state after recovery");
            is(read_file("$f->{home}/.setting"), "new\n",
                "$kind/$action: reapply installs current winner");
        }
    }
};

case_test 'migrate-names refuses held legacy lock (deterministic pipe barrier)' => sub {
    my $f = fixture();
    write_file("$f->{generic}/common/pkg/.setting", "generic\n");
    write_file($f->{old_config}, "dotfiles_dir=$f->{generic}\n");

    pipe(my $ready_r, my $ready_w) or die $!;
    pipe(my $release_r, my $release_w) or die $!;
    my $pid = fork();
    defined $pid or die $!;
    if (!$pid) {
        close $ready_r;
        close $release_w;
        local %ENV = %{$f->{env}};
        my $guard = Envmaker::TargetGuard->new(mode => 'legacy', legacy_names => 1);
        print {$ready_w} "R";
        close $ready_w;
        local $SIG{ALRM} = sub { POSIX::_exit(124) };
        alarm 20;
        read($release_r, my $go, 1);
        close $release_r;
        $guard->finish;
        POSIX::_exit(0);
    }
    close $ready_w;
    close $release_r;
    local $SIG{ALRM} = sub { die "Lock holder readiness timeout\n" };
    alarm 20;
    read($ready_r, my $ready, 1) == 1 or die "Lock holder failed";
    close $ready_r;

    for my $flag ('--dry-run', '--yes') {
        my ($ok, $out, $err) = envmaker($f, $flag, 'migrate-names');
        ok(!$ok, "migrate-names $flag refuses while legacy lock is held");
        like($err, qr/lock is held/, "refusal reports held lock ($flag)");
    }
    # Normal command also refuses without creating a separate new lock.
    my ($norm_ok, undef, $norm_err) = envmaker($f, '--yes', 'execstow', 'restow');
    ok(!$norm_ok && $norm_err =~ /migrate-names/, 'normal command refuses while legacy lock is held');
    ok(!-e $f->{new_lock} && !-e $f->{new_owner} && !-e $f->{new_config},
        'held legacy lock prevents creating any new lock or moving config');

    print {$release_w} "G";
    close $release_w;
    waitpid($pid, 0);
    is($?, 0, 'legacy lock holder exited cleanly');
    alarm 0;

    my ($mig_ok, $mig_out, $mig_err) = envmaker($f, '--yes', 'migrate-names');
    ok($mig_ok, 'migrate-names succeeds once legacy lock is released') or diag($mig_err, $mig_out);
    ok(!-e $f->{old_lock} && -f $f->{new_lock} && -f $f->{new_config}, 'migration completed cleanly');
};

case_test 'migrate-names refuses conflicting old/new configs, state, locks, and replaced stack links' => sub {
    # 1. Conflicting configs (different content) without pre-existing old lock.
    {
        my $f = fixture();
        write_file("$f->{generic}/common/pkg/.setting", "generic\n");
        write_file($f->{old_config}, "dotfiles_dir=$f->{generic}\n");
        write_file($f->{new_config}, "dotfiles_dir=$f->{personal}\n");
        for my $flag ('--dry-run', '--yes') {
            my ($ok, $out, $err) = envmaker($f, $flag, 'migrate-names');
            ok(!$ok, "conflicting configs refused ($flag)");
            like($err, qr/Conflicting configuration files/, "conflict diagnostic ($flag)");
        }
        is(read_file($f->{old_config}), "dotfiles_dir=$f->{generic}\n", 'old config preserved');
        is(read_file($f->{new_config}), "dotfiles_dir=$f->{personal}\n", 'new config preserved');
        ok(!-e $f->{old_lock} && !-e $f->{new_lock}, 'conflict refusal leaves no lock behind');
    }

    # 2. Conflicting new state, new lock, or new owner.
    for my $conflict (qw(new-state new-lock new-owner)) {
        my $f = fixture();
        write_file("$f->{generic}/common/pkg/.setting", "generic\n");
        write_file($f->{old_config}, "dotfiles_dir=$f->{generic}\n");
        if ($conflict eq 'new-state') {
            make_path($f->{new_state});
        } elsif ($conflict eq 'new-lock') {
            write_file($f->{new_lock}, '');
        } else {
            write_file($f->{new_owner}, "{}\n");
        }
        for my $flag ('--dry-run', '--yes') {
            my ($ok, $out, $err) = envmaker($f, $flag, 'migrate-names');
            ok(!$ok, "$conflict refused ($flag)");
            like($err, qr/Conflicting new/, "$conflict diagnostic ($flag)");
        }
        ok(-f $f->{old_config}, "$conflict leaves old config untouched");
    }

    # 3. Replaced managed link in legacy stack is preserved and refuses migration.
    {
        my $f = fixture();
        write_file("$f->{generic}/common/pkg/.setting", "generic\n");
        write_file($f->{old_config}, "source.generic=$f->{generic}\nsource.personal=$f->{personal}\n");
        ok(apply_legacy_stack($f), 'legacy stack applied');
        unlink "$f->{home}/.setting" or die $!;
        write_file("$f->{home}/.setting", "human replacement\n");
        for my $flag ('--dry-run', '--yes') {
            my ($ok, $out, $err) = envmaker($f, $flag, 'migrate-names');
            ok(!$ok, "replaced stack link refused ($flag)");
            like($err, qr/preserving replacement/, "replacement diagnostic ($flag)");
        }
        is(read_file("$f->{home}/.setting"), "human replacement\n", 'human file preserved');
        ok(-d $f->{old_state} && -f $f->{old_config}, 'legacy state/config preserved');
    }

    # 4. Unsafe symlinked legacy state path refused.
    {
        my $f = fixture();
        make_path("$f->{base}/elsewhere", dirname($f->{old_state}));
        symlink "$f->{base}/elsewhere", $f->{old_state} or die $!;
        my ($ok, undef, $err) = envmaker($f, '--yes', 'migrate-names');
        ok(!$ok && $err =~ /Unsafe legacy state/, 'symlinked legacy state refused');
        ok(-l $f->{old_state} && -d "$f->{base}/elsewhere", 'symlink target untouched');
    }

    # 5. Conflicting old and new state during recover refuses.
    {
        my $f = fixture();
        make_path($f->{old_state}, $f->{new_state});
        my ($ok, undef, $err) = envmaker($f, 'recover', 'inspect');
        ok(!$ok && $err =~ /Conflicting/, 'recover refuses conflicting old and new state');
    }
};

case_test 'migration preserves replacements at control-state mutations' => sub {
    for my $case (
        ['before publication', 'old_config', 'before-publish', 0, 0],
        ['destination appeared', 'new_config', 'before-publish', 0, 0],
        ['after publication', 'old_config', 'before-unlink', 0, 1],
        ['published copy changed', 'new_config', 'before-unlink', 0, 1],
        ['duplicate source changed', 'old_config', 'before-unlink', 1, 1],
        ['duplicate survivor changed', 'new_config', 'before-unlink', 1, 1],
        ['move directory changed', 'old_dir', 'before-rmdir', 0, 1],
        ['duplicate directory changed', 'old_dir', 'before-rmdir', 1, 1],
        ['legacy state root changed', 'old_state', 'before-state-removal', 0, 1],
    ) {
        my ($name, $entry, $boundary, $duplicate, $published) = @$case;
        my $f = fixture();
        $f->{old_dir} = dirname($f->{old_config});
        my $config = "dotfiles_dir=$f->{generic}\n";
        my $edited_config = "$config# edited during migration\n";
        my $state_marker = "legacy state\n";
        write_file($f->{old_config}, $config);
        write_file($f->{new_config}, $config) if $duplicate;
        write_file("$f->{old_state}/marker", $state_marker);

        my $replacement = "$f->{base}/replacement";
        if ($entry eq 'old_dir') {
            # An empty replacement would be removed by an unchecked rmdir.
            make_path($replacement);
        } elsif ($entry eq 'old_state') {
            write_file("$replacement/marker", "replacement state\n");
        } else {
            write_file($replacement, $edited_config);
        }
        my @replacement_stat = lstat $replacement or die "$replacement: $!";
        write_file("$f->{base}/ReplaceMigrationEntry.pm", <<'PERL');
package ReplaceMigrationEntry;
use Envmaker::TargetGuard;
no warnings 'redefine';
my ($path, $replacement, $boundary) = @ENV{qw(TEST_ENTRY TEST_REPLACEMENT TEST_BOUNDARY)};
sub replace_at {
    return unless $_[0] eq $boundary;
    if (-d $path) {
        rename $path, "$replacement.displaced" or die "Displace $path: $!";
    }
    rename $replacement, $path or die "Install replacement at $path: $!";
}
INIT {
    my $snapshot_check = Envmaker::TargetGuard->can('require_file_snapshot');
    if ($snapshot_check) {
        my $destination_checks = 0;
        *Envmaker::TargetGuard::require_file_snapshot = sub {
            # The second absence check follows staging. Both source and
            # destination cases run before the corresponding real check.
            if ($boundary eq 'before-publish' && $_[0] eq $path
                    && ($path eq $ENV{TEST_OLD_CONFIG} || ++$destination_checks == 2)) {
                replace_at('before-publish');
            }
            return $snapshot_check->(@_);
        };
    }
    for my $hook (
        ['check_config_before_unlink', 'before-unlink', 1],
        ['check_old_config_dir', 'before-rmdir', 1],
        ['check_legacy_state_removal', 'before-state-removal', 2],
    ) {
        my ($function, $point, $ordinal) = @$hook;
        my $original = main->can($function) or next;
        my $seen = 0;
        no strict 'refs';
        *{"main::$function"} = sub {
            replace_at($point) if ++$seen == $ordinal;
            return $original->(@_);
        };
    }
}
1;
PERL
        {
            local $f->{env}{TEST_ENTRY} = $f->{$entry};
            local $f->{env}{TEST_REPLACEMENT} = $replacement;
            local $f->{env}{TEST_BOUNDARY} = $boundary;
            local $f->{env}{TEST_OLD_CONFIG} = $f->{old_config};
            my ($ok, undef, $err) = run_cmd($f, $perl, "-I$f->{base}", "-I$repo/bin", '-MReplaceMigrationEntry',
                "$repo/bin/migrate_names.pl", $stow_exec, $version, '--preview', 0, '--reapply-mode', 'none');
            ok(!$ok, "$name: migration refuses");
            like($err, qr/Migration input changed: \Q$f->{$entry}\E.*Reconcile before retrying.*stack teardown/s,
                "$name: diagnostic names the changed input");
        }
        my @remaining = lstat $f->{$entry};
        is_deeply([@remaining ? @remaining[0, 1] : ()], [@replacement_stat[0, 1]],
            "$name: replacement inode survives");

        if ($entry eq 'old_dir' || $entry eq 'old_state') {
            ok(!-e $f->{old_config}, "$name: prior config step completed");
        } else {
            my $expected = $entry eq 'old_config' ? $edited_config : $config;
            is(-f $f->{old_config} ? read_file($f->{old_config}) : undef, $expected,
                "$name: legacy config bytes survive");
        }
        if ($published || $entry eq 'new_config') {
            my $expected = $entry eq 'new_config' ? $edited_config : $config;
            is(-f $f->{new_config} ? read_file($f->{new_config}) : undef, $expected,
                "$name: destination config bytes survive");
        } else {
            ok(!-e $f->{new_config}, "$name: no config published");
        }
        if ($entry eq 'old_dir') {
            my @entries;
            if (opendir my $dh, $f->{old_dir}) {
                @entries = readdir $dh;
                closedir $dh or die "$f->{old_dir}: $!";
            }
            is_deeply([sort @entries], ['.', '..'], "$name: replacement directory remains empty");
        }
        my $marker = "$f->{old_state}/marker";
        my $expected_marker = $entry eq 'old_state' ? "replacement state\n" : $state_marker;
        is(-f $marker ? read_file($marker) : undef, $expected_marker, "$name: state bytes survive");

        # Reconcile the two configs in favor of the edit, or move the
        # replacement directory aside and restore the original directory.
        if (-d "$replacement.displaced" && -d $f->{$entry}) {
            rename $f->{$entry}, $replacement or die $!;
            rename "$replacement.displaced", $f->{$entry} or die $!;
        } elsif (-f $f->{old_config} && -f $f->{new_config}) {
            write_file($f->{old_config}, $edited_config);
            write_file($f->{new_config}, $edited_config);
        }
        my ($retry, $out, $err) = envmaker($f, '--yes', 'migrate-names');
        ok($retry, "$name: retry succeeds after reconciliation") or diag($err, $out);
        ok(!-e $f->{old_config} && !-e $f->{old_state} && !-e $f->{old_lock},
            "$name: retry leaves no legacy config, state, or lock");
        my $expected_config = $entry =~ /_config$/ ? $edited_config : $config;
        like(-f $f->{new_config} ? read_file($f->{new_config}) : '', qr/\A\Q$expected_config\E/,
            "$name: retry keeps the reconciled config bytes");
    }
};

case_test 'migrate-names is safe to rerun after interruption at any step' => sub {
    # Interruption point 1: after step 4 (old stack links unlinked, applied.json has generation: null),
    # before config move / state removal.
    {
        my $f = fixture();
        write_file("$f->{generic}/common/pkg/.setting", "generic\n");
        write_file("$f->{personal}/common/pkg/.setting", "personal\n");
        write_file($f->{old_config}, "source.generic=$f->{generic}\nsource.personal=$f->{personal}\n");
        ok(apply_legacy_stack($f), 'point 1: legacy stack applied');
        {
            local %ENV = %{$f->{env}};
            my $runtime = stow_runtime();
            my $state = Envmaker::OverlayState->new(mode => 'stack', runtime => $runtime, legacy_names => 1);
            $state->delete_applied;
        }
        ok(!-l "$f->{home}/.setting" && -d $f->{old_state} && -f $f->{old_config}, 'point 1: interrupted state prepared');
        my ($ok, $out, $err) = envmaker($f, '--yes', 'migrate-names');
        ok($ok, 'point 1: rerun completes migration') or diag($err, $out);
        ok(!-e $f->{old_config} && !-e $f->{old_state} && !-e $f->{old_lock}, 'point 1: all old paths removed');
        is(read_file("$f->{home}/.setting"), "personal\n", 'point 1: stack links reapplied');
    }

    # Interruption point 2: identical config already copied to new_config, old_config still present.
    {
        my $f = fixture();
        write_file("$f->{generic}/common/pkg/.setting", "generic\n");
        my $cfg = "source.generic=$f->{generic}\nsource.personal=$f->{personal}\n";
        write_file($f->{old_config}, $cfg);
        write_file($f->{new_config}, $cfg);
        {
            local %ENV = %{$f->{env}};
            my $g = Envmaker::TargetGuard->new(mode => 'legacy', legacy_names => 1);
            $g->finish;
        }
        my ($ok, $out, $err) = envmaker($f, '--yes', 'migrate-names');
        ok($ok, 'point 2: identical duplicate config rerun succeeds') or diag($err, $out);
        ok(!-e $f->{old_config} && -f $f->{new_config} && !-e $f->{old_lock}, 'point 2: cleaned up duplicate old config');
        is(read_file("$f->{home}/.setting"), "generic\n", 'point 2: stack links reapplied');
    }

    # Interruption point 3: config already moved and old_state removed, old_owner (cleared) + old_lock remain.
    {
        my $f = fixture();
        write_file("$f->{generic}/common/pkg/.setting", "generic\n");
        write_file($f->{new_config}, "dotfiles_dir=$f->{generic}\n");
        {
            local %ENV = %{$f->{env}};
            my $g = Envmaker::TargetGuard->new(mode => 'legacy', legacy_names => 1);
            $g->clear_owner_state;
            $g->finish;
        }
        my ($ok, $out, $err) = envmaker($f, '--yes', 'migrate-names');
        ok($ok, 'point 3: rerun after state removal succeeds') or diag($err, $out);
        ok(!-e $f->{old_lock} && !-e $f->{old_owner} && -f $f->{new_lock}, 'point 3: old lock/owner removed');
        is(read_file("$f->{home}/.setting"), "generic\n", 'point 3: legacy links applied');
    }

    # Interruption point 4: only old_lock remains (old_config, old_state, old_owner already gone).
    {
        my $f = fixture();
        write_file("$f->{generic}/common/pkg/.setting", "generic\n");
        write_file($f->{new_config}, "dotfiles_dir=$f->{generic}\n");
        write_file($f->{old_lock}, '');
        chmod 0600, $f->{old_lock} or die $!;
        my ($ok, $out, $err) = envmaker($f, '--yes', 'migrate-names');
        ok($ok, 'point 4: rerun with only old lock succeeds') or diag($err, $out);
        ok(!-e $f->{old_lock} && -f $f->{new_lock}, 'point 4: old lock removed, new lock created');
        is(read_file("$f->{home}/.setting"), "generic\n", 'point 4: legacy links applied');
    }
};

case_test 'old version recreating old lock after migration causes refusal instead of silent split lock' => sub {
    my $f = fixture();
    write_file("$f->{generic}/common/pkg/.setting", "generic\n");
    write_file($f->{old_config}, "dotfiles_dir=$f->{generic}\n");
    my ($ok, $out, $err) = envmaker($f, '--yes', 'migrate-names');
    ok($ok, 'initial migration succeeds') or diag($err, $out);

    # Simulate an old version accidentally running afterwards and creating ~/.dotfiletracker-lock.
    write_file($f->{old_lock}, '');
    chmod 0600, $f->{old_lock} or die $!;
    my ($norm_ok, undef, $norm_err) = envmaker($f, 'execstow', 'restow');
    ok(!$norm_ok && $norm_err =~ /migrate-names/, 'new version refuses once old lock reappears');
    my ($mig_ok, undef, $mig_err) = envmaker($f, '--yes', 'migrate-names');
    ok(!$mig_ok && $mig_err =~ /Conflicting new lock/, 'migrate-names refuses conflicting new/old locks safely');
    unlike($mig_err, $reapply_hint, 'metadata refusal prints no reapply hint');
};

case_test 'failed final reapply keeps its status and prints one Bash-safe retry hint' => sub {
    my $f = fixture();
    # Ordered explicit sources, one with whitespace in its path.
    $f->{personal} = "$f->{base}/personal src";
    make_path("$f->{personal}/parts");
    write_file("$f->{generic}/common/pkg/.setting", "generic\n");
    write_file("$f->{personal}/common/pkg/.setting", "personal\n");
    write_file($f->{old_config}, "source.generic=$f->{generic}\nsource.personal=$f->{personal}\n");
    my $applied = apply_legacy_stack($f);
    ok($applied && $applied->{generation}, 'legacy stack generation applied') or diag($@);
    like(readlink("$f->{home}/.setting"), qr{\.local/state/dotfiletracker/stow/}, 'old link points into dotfiletracker state');

    # A new source target absent from the old manifest, obstructed by a regular file.
    write_file("$f->{personal}/common/pkg/.newtarget", "new target\n");
    my $obstruction = "human file\nkeep me\n";
    write_file("$f->{home}/.newtarget", $obstruction);
    my @sources = ('--source', "generic=$f->{generic}", '--source', "personal=$f->{personal}");

    my ($dry_status, $dry_out, $dry_err) = run_status($f, 'bash', "$repo/envmaker.sh", '--dry-run', @sources, 'migrate-names');
    is($dry_status, 0, 'dry-run succeeds') or diag($dry_err, $dry_out);
    unlike($dry_err, $reapply_hint, 'dry-run prints no reapply hint');

    my ($status, $out, $err) = run_status($f, 'bash', "$repo/envmaker.sh", '--yes', @sources, 'migrate-names');
    isnt($status, 0, 'migrate-names exits non-zero when the final reapply fails') or diag($err, $out);
    like($out, qr/Removed legacy lock and ownership metadata/, 'metadata migration finished before the reapply');
    like($err, qr/\.newtarget/, 'original reapply error names the obstructed target');
    my @hints = $err =~ /$reapply_hint/g;
    is(scalar @hints, 1, 'exactly one reapply hint on stderr') or diag($err);
    unlike($out, $reapply_hint, 'hint is not printed on stdout');
    like($err, qr/\(exit \Q$status\E\)/, 'hint names the exact reapply status');
    my ($recover_cmd) = $err =~ /; if (.+?) reports a pending operation/;
    my ($rerun_cmd) = $err =~ /then rerun from this directory: (.+)$/m;
    ok(defined $recover_cmd && defined $rerun_cmd, 'hint renders recover and rerun commands') or diag($err);
    $rerun_cmd //= '';
    $recover_cmd //= '';
    like($rerun_cmd, qr/--source\ generic=.*--source\ personal=.*execstow\ stow$/x, 'rerun keeps ordered --source options');

    ok(!-e $f->{old_config} && -f $f->{new_config}, 'config moved');
    ok(!-e $f->{old_state} && !-e $f->{old_lock} && !-e $f->{old_owner}, 'old state, lock and owner removed');
    ok(!-e "$f->{home}/.setting" && !-l "$f->{home}/.setting", 'old-generation link removed');
    ok(!-l "$f->{home}/.newtarget", 'obstruction is not replaced by a link');
    is(read_file("$f->{home}/.newtarget"), $obstruction, 'obstruction bytes unchanged');

    # The rendered commands are Bash-safe: run them exactly as printed.
    my ($insp_status, $insp_out, $insp_err) = run_status($f, 'bash', '-c', $recover_cmd);
    # Status 2 with this message: the stack apply failed before its transaction.
    is($insp_status, 2, 'rendered recover inspect runs') or diag($insp_err, $insp_out);
    like($insp_err, qr/No pending operation to recover/, 'recover inspect finds no pending new-state operation');
    my ($again_status, undef, $again_err) = run_status($f, 'bash', '-c', $rerun_cmd);
    is($again_status, $status, 'rendered rerun reproduces the same status while obstructed') or diag($again_err);
    unlike($again_err, $reapply_hint, 'a plain execstow failure prints no migration hint');

    rename "$f->{home}/.newtarget", "$f->{base}/newtarget.moved" or die $!;
    my ($retry_status, $retry_out, $retry_err) = run_status($f, 'bash', '-c', $rerun_cmd);
    is($retry_status, 0, 'rendered rerun succeeds after moving the obstruction') or diag($retry_err, $retry_out);
    like(readlink("$f->{home}/.setting") // '', qr{\.local/state/envmaker/stow/generation_}, 'retry links into envmaker state');
    is(read_file("$f->{home}/.setting"), "personal\n", 'retry keeps source order precedence');
    is(read_file("$f->{home}/.newtarget"), "new target\n", 'retry links the formerly obstructed target');
    is(read_file("$f->{base}/newtarget.moved"), $obstruction, 'moved obstruction intact');
};

case_test 'no reapply hint for no-op, no-reapply or successful migrations' => sub {
    # No-reapply: only an old lock and no configuration or override.
    my $f = fixture();
    write_file($f->{old_lock}, '');
    chmod 0600, $f->{old_lock} or die $!;
    my ($status, $out, $err) = run_status($f, 'bash', "$repo/envmaker.sh", '--yes', 'migrate-names');
    is($status, 0, 'no-reapply migration succeeds') or diag($err, $out);
    unlike($out, qr/Reapplying dotfiles/, 'no reapply was attempted');
    unlike($err, $reapply_hint, 'no-reapply migration prints no hint');

    ($status, $out, $err) = run_status($f, 'bash', "$repo/envmaker.sh", '--yes', 'migrate-names');
    is($status, 0, 'no-op rerun succeeds');
    like($out, qr/nothing to migrate/, 'rerun is a no-op');
    unlike($err, $reapply_hint, 'no-op rerun prints no hint');

    # Successful reapply.
    my $g = fixture();
    write_file("$g->{generic}/common/pkg/.setting", "generic\n");
    write_file($g->{old_config}, "dotfiles_dir=$g->{generic}\n");
    ($status, $out, $err) = run_status($g, 'bash', "$repo/envmaker.sh", '--yes', 'migrate-names');
    is($status, 0, 'migration with successful reapply succeeds') or diag($err, $out);
    like($out, qr/Reapplying dotfiles/, 'reapply ran');
    unlike($err, $reapply_hint, 'successful reapply prints no hint');
};

done_testing();
