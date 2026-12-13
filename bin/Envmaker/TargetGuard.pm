package Envmaker::TargetGuard;
use strict;
use warnings;
use Cwd qw(abs_path);
use Encode qw(encode decode FB_CROAK);
use Errno qw(ENOENT);
use Fcntl qw(:DEFAULT :flock :mode F_GETFD F_SETFD FD_CLOEXEC);
use File::Basename qw(dirname);
use File::Spec;
use File::Temp qw(tempfile);
use IO::Handle;
use JSON::PP;
use POSIX ();

sub fail { die "envmaker: $_[0]\n"; }
sub bytes { return encode('UTF-8', $_[0]); }
sub text { my $copy = $_[0]; return decode('UTF-8', $copy, FB_CROAK); }
sub json { return JSON::PP->new->utf8->canonical; }

sub same_entry {
    my ($expected, $current, @fields) = @_;
    @fields = (0, 1, 2, 4) unless @fields;
    return @$expected && @$current
        && join(':', @$expected[@fields]) eq join(':', @$current[@fields]);
}

{
    package Envmaker::TargetGuard::StagedFile;

    sub DESTROY {
        my ($self) = @_;
        local ($!, $?, $@);
        return unless defined $self->{path} && $self->{pid} == $$;
        my @named = lstat $self->{path};
        return unless Envmaker::TargetGuard::same_entry($self->{stat}, \@named, 0, 1);
        unlink $self->{path};
    }
}

# The callback prepares and closes the staging handle. Keep publication and
# the lifetime of the staging pathname together for all writers.
sub publish_staged_file {
    my ($template, $dir, $destination, $prepare, $publish_error) = @_;
    my $stage = bless { pid => $$, stat => [] }, 'Envmaker::TargetGuard::StagedFile';
    my @signals = qw(HUP INT TERM);
    # Caller handlers keep their semantics (including returning or ignoring).
    # For default termination, explicitly clean up and deliver the same signal.
    local @SIG{@signals} = map {
        my $signal = $_;
        $SIG{$signal} && $SIG{$signal} ne 'DEFAULT' ? $SIG{$signal} : sub {
            undef $stage;
            $SIG{$signal} = 'DEFAULT';
            kill $signal, $$;
        }
    } @signals;

    # No signal may interrupt tempfile between creating the file and recording
    # its identity. Restore the caller's mask before any writes or checks.
    my $signals = POSIX::SigSet->new(POSIX::SIGHUP(), POSIX::SIGINT(), POSIX::SIGTERM());
    my $previous = POSIX::SigSet->new;
    POSIX::sigprocmask(POSIX::SIG_BLOCK(), $signals, $previous)
        or fail("Cannot block staging signals: $!");
    my ($fh, $temporary);
    local $@;
    my $allocated = eval {
        ($fh, $temporary) = tempfile($template, DIR => $dir, UNLINK => 0);
        $stage->{path} = File::Spec->rel2abs($temporary);
        @{$stage->{stat}} = stat $fh or fail("Cannot inspect staging file $temporary: $!");
        1;
    };
    my $error = $@;
    {
        local ($!, $?);
        POSIX::sigprocmask(POSIX::SIG_SETMASK(), $previous)
            or fail("Cannot restore staging signal mask: $!");
    }
    die $error unless $allocated;

    my $result = $prepare->($fh, $temporary);
    rename($temporary, $destination) or fail($publish_error->());
    delete $stage->{path};
    return $result;
}

# Read bytes and metadata from the same descriptor and verify the name still
# identifies it. An absent entry is a distinct, valid observation.
sub file_snapshot {
    my ($path, $fh) = @_;
    my @named = lstat $path;
    return undef if !$fh && !@named && $! == ENOENT;
    @named && S_ISREG($named[2]) or fail("Unsafe or unavailable regular file: $path");
    if (!$fh) {
        sysopen($fh, $path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            or fail("Cannot open $path: $!");
    }
    binmode $fh or fail("Cannot set binary mode for $path: $!");
    my @opened = stat $fh;
    my @fields = (0, 1, 2, 4, 7, 9, 10);
    same_entry(\@opened, \@named, @fields) or fail("File changed before reading: $path");
    my $data = '';
    while (1) {
        my $length = read($fh, my $chunk, 65536);
        defined $length or fail("Cannot read $path: $!");
        last unless $length;
        $data .= $chunk;
    }
    @named = lstat $path;
    same_entry(\@opened, \@named, @fields) && length($data) == $opened[7]
        or fail("File changed while reading: $path");
    return { stat => \@opened, bytes => $data };
}

sub require_file_snapshot {
    my ($path, $expected, $message, @fields) = @_;
    my $current = eval { file_snapshot($path) };
    fail("$message: $@") if $@;
    return if !$expected && !$current;
    $expected && $current && same_entry($expected->{stat}, $current->{stat}, @fields)
        && $expected->{bytes} eq $current->{bytes} or fail($message);
}

sub decode_record {
    my ($file, $data) = @_;
    my $value = eval { json()->decode($data) };
    !$@ && ref($value) eq 'HASH' or fail("Invalid state JSON: $file");
    return $value;
}

sub read_json {
    my ($file) = @_;
    return undef unless -e $file || -l $file;
    my $parent = dirname($file);
    -d $parent && abs_path($parent) eq $parent or fail("Redirected state ancestor: $parent");
    -f $file && !-l $file or fail("Unsafe state file: $file");
    open my $fh, '<', $file or fail("Cannot read $file: $!");
    local $/;
    my $data = <$fh>;
    close $fh;
    return decode_record($file, $data);
}

sub _read_owner {
    my ($self) = @_;
    my $path = $self->{owner_path};
    abs_path($self->{home}) eq $self->{home} or fail("Redirected state ancestor: $self->{home}");
    $self->{expected_owner} = file_snapshot($path);
    return unless $self->{expected_owner};
    return decode_record($path, $self->{expected_owner}{bytes});
}
sub canonical_future {
    my ($path) = @_;
    $path = File::Spec->rel2abs($path);
    my @tail;
    while (!-e $path && !-l $path) {
        unshift @tail, File::Basename::basename($path);
        my $parent = dirname($path);
        $parent ne $path or fail('Cannot resolve state path');
        $path = $parent;
    }
    my $base = abs_path($path);
    defined $base && -d $base or fail("Invalid state ancestor: $path");
    for my $part (@tail) {
        next if $part eq '.';
        if ($part eq '..') { $base = dirname($base); }
        else { $base .= "/$part"; }
    }
    return $base;
}
sub state_path {
    my ($legacy) = @_;
    return canonical_future(($ENV{XDG_STATE_HOME} || "$ENV{HOME}/.local/state") . ($legacy ? '/dotfiletracker' : '/envmaker'));
}
sub legacy_paths {
    my ($home) = @_;
    my $config_home = $ENV{XDG_CONFIG_HOME} || "$ENV{HOME}/.config";
    my $state_home = $ENV{XDG_STATE_HOME} || "$ENV{HOME}/.local/state";
    return (
        config => "$config_home/dotfiletracker/config",
        state => "$state_home/dotfiletracker",
        lock => "$home/.dotfiletracker-lock",
        owner => "$home/.dotfiletracker-owner.json",
    );
}
sub existing_legacy_paths {
    my ($home) = @_;
    my %paths = legacy_paths($home);
    my @found;
    for my $key (qw(config state lock owner)) {
        push @found, $paths{$key} if -e $paths{$key} || -l $paths{$key};
    }
    return @found;
}
sub for_entry {
    my ($class, %args) = @_;
    # Every command entry uses this policy. A nested command must validate its
    # inherited open description instead of independently acquiring the lock.
    return $class->new(%args, inherit => defined $ENV{DFT_GUARD_FD});
}
sub _ownership {
    my ($self, $mode) = @_;
    my $record = $self->{record};
    return unless $record->{owner_state};
    my $owner = bytes($record->{owner_state});
    -d $owner && !-l $owner && canonical_future($owner) eq $owner
        or fail("Recorded stack state is unavailable or redirected: $owner");
    my @owner_stat = stat $owner;
    $owner_stat[4] == $< && !($owner_stat[2] & 0077)
        or fail('Recorded stack state is not private to its owner (0700 required)');
    my $pending = read_json("$owner/pending.json");
    if (!$pending && $record->{intent}) {
        $record->{intent} =~ /^[a-f0-9]{32}$/ or fail('Invalid ownership intent identity');
        my $operation = "$owner/operations/$record->{intent}";
        $pending = read_json("$operation/completed.json") || read_json("$operation/intent.json")
            or fail('Recorded operation intent is unavailable');
    }
    my $applied = read_json("$owner/applied.json");
    if ($applied) {
        exists $applied->{generation} && ($applied->{target_root} || '') eq text($self->{home}) &&
            ($applied->{state_dir} || '') eq text($owner) or fail('Invalid applied ownership receipt');
    }
    my $active = $record->{protected} || $pending || ($applied && $applied->{generation});
    !$record->{protected} || $applied || $pending or fail('Protected target has lost ownership evidence; refusing fresh adoption');
    if ($mode =~ /^legacy/) {
        !$active or fail("Stack owns this target; use recovery/stack commands with state $owner");
    } else {
        (!$active || $owner eq $self->{state}) or fail("Target is owned by a different stack state: $owner");
        (!$pending || $mode eq 'recovery' || $mode eq 'inspect') or fail("Unfinished stack operation; run recover inspect with state $owner");
    }
}
sub new {
    my ($class, %args) = @_;
    my $home = abs_path($ENV{HOME});
    defined $home && -d $home or fail('HOME must resolve to an existing directory');
    my $legacy = $args{legacy_names} ? 1 : 0;
    if (!$legacy) {
        my @existing = existing_legacy_paths($home);
        if (@existing) {
            fail('Legacy dotfiletracker paths exist (' . join(', ', @existing) . '); run envmaker.sh migrate-names first');
        }
    }
    my $self = bless {
        home => $home,
        legacy_names => $legacy,
        state => state_path($legacy),
        path => "$home/" . ($legacy ? '.dotfiletracker-lock' : '.envmaker-lock'),
        owner_path => "$home/" . ($legacy ? '.dotfiletracker-owner.json' : '.envmaker-owner.json'),
    }, $class;
    my $mode = $args{mode} || 'stack';
    my $migration = $mode eq 'migrate-names';
    my $readonly = $mode eq 'legacy-preview' || $mode eq 'inspect' || ($migration && $args{preview});
    if ($migration) {
        $legacy && !$args{inherit} or fail('Name migration requires the legacy target lock');
        -w $home && -x $home or fail("Legacy lock and ownership directory must be writable and searchable: $home");
    }
    if ($args{inherit}) {
        my $fd = $ENV{DFT_GUARD_FD};
        defined $fd && $fd =~ /^\d+$/ or fail('Missing inherited target lock');
        open $self->{fh}, '+<&', $fd or fail('Invalid inherited target lock descriptor');
        $self->{inherited_fd} = $fd;
    } else {
        if ((!-e $self->{path} && !-l $self->{path}) && (-e $self->{owner_path} || -l $self->{owner_path})) {
            fail('Target lock is missing while its ownership record remains; restore the reserved lock inode');
        }
        if ($readonly && !-e $self->{path} && !-l $self->{path}) {
            $self->{record} = {};
            return $self;
        }
        my $flags = $readonly ? O_RDONLY : O_RDWR | O_CREAT;
        if ($migration) {
            # Opening an existing inode for write access tests the same lock
            # prerequisite in both modes. Only apply may reserve a missing lock.
            $flags = O_RDWR;
            $flags |= O_CREAT | O_EXCL if !$readonly && !-e $self->{path} && !-l $self->{path};
        }
        if (-e $self->{path} || -l $self->{path}) {
            my @named = lstat $self->{path};
            S_ISREG($named[2]) or fail('Target lock must be a regular file, not a symlink or special entry');
        }
        sysopen($self->{fh}, $self->{path}, $flags | O_NOFOLLOW | O_NONBLOCK, 0600)
            or fail("Cannot open target lock $self->{path}: $!");
        $self->{created_lock} = 1 if $migration && ($flags & O_EXCL);
    }
    my @actual = stat $self->{fh};
    my @named = lstat $self->{path};
    @named && S_ISREG($named[2]) && !($named[2] & 0022) && $named[3] == 1 && $named[4] == $< &&
        $named[0] == $actual[0] && $named[1] == $actual[1]
        or fail('Target lock is a symlink, foreign file, or changed inode');
    # An inherited writer descriptor shares its open-file description with the
    # parent. Verification must never downgrade that parent's exclusive flock.
    flock($self->{fh}, ($readonly && !$args{inherit} ? LOCK_SH : LOCK_EX) | LOCK_NB)
        or fail("Target lock is held by another operation: $self->{path}; a background process may have inherited an open lock descriptor");
    # Verified duplicates and newly opened handles stay private by default.
    my $flags = fcntl($self->{fh}, F_GETFD, 0);
    defined $flags && fcntl($self->{fh}, F_SETFD, $flags | FD_CLOEXEC)
        or fail('Cannot protect target lock descriptor');
    $self->{record} = $self->_read_owner || {};
    if ($self->{record}{target}) {
        $self->{record}{target} eq text($home) or fail('Target lock belongs to another home');
    }
    $self->_ownership($migration ? 'inspect' : $mode);
    if (!$readonly && !$args{inherit}) {
        $self->{record}{target} = text($home);
        $self->{record}{holder} = { pid => $$, started => time, mode => ($migration ? 'stack' : $mode) };
        # Migration publishes ownership only when it starts changing state.
        $self->_save unless $migration;
    }
    return $self;
}
sub _save {
    my ($self) = @_;
    my $template = $self->{legacy_names} ? '.dotfiletracker-owner.XXXXXX' : '.envmaker-owner.XXXXXX';
    $self->{expected_owner} = publish_staged_file($template, $self->{home}, $self->{owner_path}, sub {
        my ($fh) = @_;
        my $data = json()->encode($self->{record}) . "\n";
        print {$fh} $data or fail('Cannot write target ownership record');
        $fh->flush && $fh->sync or fail('Cannot sync target ownership record');
        my @staged = stat $fh or fail('Cannot inspect staged target ownership record');
        close $fh or fail('Cannot close target ownership record');
        require_file_snapshot($self->{owner_path}, $self->{expected_owner},
            "Target ownership record changed before publication: $self->{owner_path}; reconcile before retrying"
            . ($self->{legacy_names} ? '. Earlier stack teardown may already have run' : ''));
        return { stat => \@staged, bytes => $data };
    }, sub { 'Cannot publish target ownership record' });
}
sub clear_owner_state {
    my ($self) = @_;
    return unless $self->{fh};
    $self->{record}{owner_state} = undef;
    $self->{record}{protected} = 0;
    $self->{record}{intent} = undef;
    $self->_save;
}
sub _check_legacy_lock {
    my ($self) = @_;
    my @actual = stat $self->{fh};
    my @named = lstat $self->{path};
    @named && S_ISREG($named[2]) && same_entry(\@actual, \@named, 0, 1)
        or fail("Legacy target lock changed before removal: $self->{path}; reconcile before retrying. Earlier stack teardown may already have run");
}

sub remove_for_migration {
    my ($self) = @_;
    return unless $self->{fh};
    $self->{legacy_names} or fail('remove_for_migration is restricted to legacy metadata');
    my $message = "Legacy ownership record changed before removal: $self->{owner_path}; reconcile before retrying. Earlier stack teardown may already have run";
    $self->_check_legacy_lock;
    require_file_snapshot($self->{owner_path}, $self->{expected_owner}, $message);
    if ($self->{expected_owner}) {
        $self->_check_legacy_lock;
        unlink $self->{owner_path} or fail("Cannot remove legacy ownership record $self->{owner_path}: $!");
        $self->{expected_owner} = undef;
    }
    require_file_snapshot($self->{owner_path}, undef, $message);
    $self->_check_legacy_lock;
    unlink $self->{path} or fail("Cannot remove legacy target lock $self->{path}: $!");
    close $self->{fh};
    delete $self->{fh};
}
sub claim {
    my ($self, $intent) = @_;
    $self->{record}{owner_state} = text($self->{state});
    $self->{record}{protected} = 1;
    $self->{record}{intent} = $intent;
    $self->_save;
}
sub published {
    my ($self, $generation) = @_;
    $self->{record}{protected} = $generation ? 1 : 0;
    $self->{record}{intent} = undef;
    $self->_save;
}
sub inherited_fd {
    my ($self) = @_;
    # Call only in the intended internal child, after fork. Never change the
    # parent's flags just to launch Stow or a nested guarded command.
    # Forward one verified handle, not an accumulating chain of originals.
    # This is child-local for the same reason as clearing CLOEXEC below.
    if (defined $self->{inherited_fd} && $self->{inherited_fd} != fileno($self->{fh})) {
        POSIX::close(delete $self->{inherited_fd}) == 0 or fail('Cannot close original target lock handoff');
    }
    my $flags = fcntl($self->{fh}, F_GETFD, 0);
    defined $flags && fcntl($self->{fh}, F_SETFD, $flags & ~FD_CLOEXEC)
        or fail('Cannot inherit target lock');
    return fileno($self->{fh});
}
sub exec_external {
    my ($self, @command) = @_;
    # Perl stack hooks use this boundary; shell discovery/hooks close their
    # handoff in dft_run_external so Bash keeps command lookup and ENOEXEC.
    # Close both the verified duplicate and the original internal handoff, if
    # present. Never LOCK_UN: these copies share the parent's open description.
    my $fd = delete $ENV{DFT_GUARD_FD};
    my $own_fd = ref($self) && $self->{fh} ? fileno($self->{fh}) : undef;
    if (defined $own_fd) {
        close $self->{fh} or fail('Cannot close external target lock copy');
        delete $self->{fh};
    }
    if (defined $fd && (!defined $own_fd || $fd ne $own_fd)) {
        $fd =~ /^\d+$/ && POSIX::close($fd) == 0
            or fail('Cannot close inherited external target lock copy');
    }
    exec { $command[0] } @command;
    warn "Cannot execute external command: $!\n";
    POSIX::_exit(127);
}
sub finish {
    my ($self) = @_;
    return unless $self->{fh};
    # A guarded descendant may have published a generation. Preserve that
    # descendant's ownership update instead of writing the parent's old copy.
    $self->{record} = $self->_read_owner or fail('Target ownership record disappeared while locked');
    ($self->{record}{target} || '') eq text($self->{home}) or fail('Target ownership record changed while locked');
    $self->{record}{holder} = undef;
    $self->_save;
    # No LOCK_UN: inherited descriptors share the flock. Kernel close/release
    # keeps the target locked until every actual mutator has exited.
    close $self->{fh};
    delete $self->{fh};
}
1;
