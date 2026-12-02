#!/usr/bin/env perl
# Legacy (single-repository) link listing for envmaker's ls and del.
# One walk supplies ls, del --dry-run and del; one unlink boundary removes
# what the walk found. Paths stay raw bytes throughout.
#
# Ownership: a symlink belongs to the configured root when its own link text,
# read against the link's physical directory, is the root or lies below it
# (the checkout, or the configured path as written). The text is read as text:
# no entry it names is inspected and nothing is followed. Only the leading
# ".." components of a relative text are applied. Any other ".." (after a
# named component, or anywhere in an absolute text) is never resolved. A link
# with such a text cannot be classified: the scan reports it and exits with
# status 5 before anything is listed or unlinked (see link_destination).
#
# One root: envmaker resolves the root once for discovery and Stow and passes
# it as RESOLVED. The scan protects that directory and counts its links, and
# stops when the configured path names another directory. A configured root
# with a "." or ".." component is refused before anything is read: such a
# spelling can name one directory to the kernel and another as text.
#
# Traversal: all of HOME, entering each directory by a no-follow open whose
# identity matches the entry that was inspected, and looking children up only
# relative to that open directory. The opened directory must be on HOME's mount
# (Linux: the mount id of the open descriptor, so bind mounts count; elsewhere
# its device), checked on the descriptor itself and again for every parent at
# unlink time. It skips the checkout, envmaker's state directory, and every
# entry on the configured paths of the root, the state directory, the target
# lock and the ownership record, resolved physically like the kernel (symlinked
# aliases and their resolved targets included).
#
# Any read, inspection or identity failure other than an entry that vanished
# makes the scan incomplete: nothing is printed and the exit status is 2.
# Records are printed only when every link below HOME was classified.
use strict;
use warnings;
no warnings 'recursion';
use File::Basename ();
use Cwd ();
use File::Spec;
use Errno qw(ENOENT EINVAL ELOOP ENOTDIR);
use Fcntl qw(:mode O_RDONLY O_DIRECTORY O_NOFOLLOW);
# Sub-second ctime tells a recreated link apart even when its inode number is
# reused. Every inspection goes through Time::HiRes::lstat.
use Time::HiRes ();

my $FIELDS = 4;    # identity, display path, relative path, link text
my $FDINFO = '/proc/self/fdinfo';

sub usage {
    print "Usage: legacy_links.pl scan HOME ROOT RESOLVED\n       legacy_links.pl unlink HOME RECORDS\n",
        "scan prints NUL-separated records of links into ROOT (the configured path) and RESOLVED\n",
        "(the absolute root envmaker resolved for Stow); unlink rechecks and removes them.\n",
        "ROOT must not contain a \".\" or \"..\" path component.\n",
        "Exit status: 0 complete, 2 incomplete scan, 3 refused or ambiguous root, 4 change detected,\n",
        "5 a link text with \"..\" could not be classified (only the leading \"..\" of a relative text\n",
        "is applied), 1 other error.\n";
}

sub stop {
    my ($code, $message) = @_;
    print STDERR "envmaker.sh: $message\n";
    exit $code;
}

# Lexical normalization of an absolute path: no symlink is followed. Only for
# paths where that is exact (no ".." after a symlink): root spellings without
# "." or ".." components.
sub normalize {
    my ($path) = @_;
    my @parts;
    for my $part (split m{/+}, $path) {
        next if $part eq '' || $part eq '.';
        if ($part eq '..') { pop @parts; next; }
        push @parts, $part;
    }
    return '/' . join('/', @parts);
}

sub has_dot_component {
    my ($path) = @_;
    return scalar grep { $_ eq '.' || $_ eq '..' } split m{/+}, $path;
}

sub below {
    my ($path, $root) = @_;
    return $root eq '/' ? $path ne '/' : index($path, "$root/") == 0;
}

sub child_path {
    my ($directory, $name) = @_;
    return $directory eq '/' ? "/$name" : "$directory/$name";
}

# Follows an absolute path the way the kernel would, component by component and
# without any lexical normalization first, but keeps going through missing
# entries and dangling symlinks lexically. Returns the physical location of every
# entry passed (including each symlink in an alias chain), the final resolved
# path, and an error text when an entry cannot be inspected for any reason
# other than being missing, a link cannot be read, or the links loop.
sub trace {
    my ($path) = @_;
    my @pending = grep { length } split m{/+}, $path;
    my ($current, $hops, @entries) = ('/', 0);
    while (@pending) {
        my $part = shift @pending;
        next if $part eq '.';
        if ($part eq '..') { $current = File::Basename::dirname($current); next; }
        my $location = child_path($current, $part);
        push @entries, $location;
        my @stat = lstat $location;
        if (!@stat) {
            return (undef, undef, "cannot inspect $location: $!") unless $! == ENOENT || $! == ENOTDIR;
            $current = $location;    # missing: continue lexically
            next;
        }
        if (S_ISLNK($stat[2])) {
            ++$hops <= 40 or return (undef, undef, "too many symbolic links in $path");
            my $text = readlink $location;
            defined $text or return (undef, undef, "cannot read link $location: $!");
            unshift @pending, grep { length } split m{/+}, $text;
            $current = '/' if $text =~ m{^/};
            next;
        }
        $current = $location;
    }
    return (\@entries, $current, undef);
}

sub home_paths {
    my ($home) = @_;
    defined $home && $home =~ m{^/} or stop(3, 'HOME must be an absolute path');
    (my $display = $home) =~ s{/+$}{};
    $display = '/' if $display eq '';
    my $physical = Cwd::abs_path($home);
    defined $physical && -d $physical or stop(3, "HOME must resolve to an existing directory: $home");
    my @stat = stat $physical or stop(3, "Cannot stat HOME: $!");
    return ($display, $physical, "$stat[0]:$stat[1]", $stat[0]);
}

# Device and inode of PATH when it is a directory (FOLLOW: through a final
# symlink). Returns (identity) for a directory, () for anything else or a
# missing entry, and (undef, error text) when it cannot be inspected.
sub directory_identity {
    my ($path, $follow) = @_;
    my @stat = $follow ? stat $path : lstat $path;
    if (!@stat) {
        return () if $! == ENOENT || $! == ENOTDIR;
        return (undef, "cannot inspect $path: $!");
    }
    return S_ISDIR($stat[2]) ? (identity(@stat)) : ();
}

# The one root boundary of ls and del. A configured root with a "." or ".."
# component is refused before anything is read: behind a symlink such a
# spelling names one directory to the kernel and another as text, and links
# cannot be assigned to it safely. The root is also ambiguous when it is
# empty, the filesystem root, or HOME itself or one of its ancestors (every
# home link would then count), and when the configured path does not name the
# directory that envmaker resolved for discovery and Stow (RESOLVED): Stow
# would then link from one directory while this scan protected another.
sub roots {
    my ($configured, $resolved, $physical_home, $display_home) = @_;
    defined $configured && length $configured or stop(3, 'Ambiguous dotfiles root: the configured path is empty');
    if (has_dot_component($configured)) {
        my $plain = defined $resolved && $resolved =~ m{^/} && !has_dot_component($resolved) ? " ($resolved)" : '';
        stop(3, "Refusing the dotfiles root $configured: it has a \".\" or \"..\" path component, and ls and del"
            . " accept only a plain path. Configure the plain path of the dotfiles directory$plain and run the command again."
            . ' No link was changed.');
    }
    defined $resolved && $resolved =~ m{^/} && !has_dot_component($resolved)
        or stop(3, 'Ambiguous dotfiles root: the resolved root must be an absolute path without "." or ".." components');
    # Without "." and "..", the spelling as written and the path the kernel
    # follows name the same directory; normalize only drops extra slashes.
    my $absolute = File::Spec->rel2abs($configured);
    my $written = normalize($absolute);
    my $effective = normalize($resolved);
    my ($entries, $physical, $error) = trace($absolute);
    defined $error and stop(2, "Incomplete scan: cannot resolve the configured dotfiles path $configured: $error");
    my @identities;
    for my $candidate ([ $resolved, 1 ], [ $physical, 0 ]) {
        my ($identity, $problem) = directory_identity(@$candidate);
        defined $problem
            and stop(2, "Incomplete scan: cannot resolve the configured dotfiles path $configured: $problem");
        push @identities, $identity;
    }
    my ($effective_id, $physical_id) = @identities;
    # The checkout is never entered, by path and by identity.
    my %checkout = map { $_ => 1 } grep { defined } $effective_id, $physical_id;
    if (defined $effective_id || defined $physical_id) {
        defined $effective_id && defined $physical_id && $effective_id eq $physical_id
            or stop(3, "Ambiguous dotfiles root: $configured does not name the directory that envmaker resolved ($effective)");
    }
    for my $root ($written, $physical, $effective) {
        for my $home ($physical_home, normalize($display_home)) {
            $root ne '/' && $root ne $home && !below($home, $root)
                or stop(3, "Ambiguous dotfiles root: $configured contains HOME or is the filesystem root");
        }
    }
    return ([ $written, $physical, $effective ], $entries, \%checkout);
}

# Where the link text TEXT, found in the physical directory DIRECTORY, points,
# read as text only: no entry is inspected and nothing is followed. "." is
# dropped. A ".." is applied in one case only: in a relative text, while no
# component of the text has been named yet. It then steps up from DIRECTORY,
# which is physical, so its parent is the parent in its path. This is the
# form Stow writes for every nested link. After a named component, ".." means
# the parent of wherever that component leads, which only the filesystem can
# tell, and the scan never asks it. In an absolute text no ".." is applied,
# wherever it stands: Stow writes no such text. Returns the path, or nothing
# for a text with any other "..": that link cannot be classified.
sub link_destination {
    my ($directory, $text) = @_;
    my $absolute = $text =~ m{^/};
    my @parts = $absolute ? () : grep { length } split m{/+}, $directory;
    my $named = 0;
    for my $part (grep { length } split m{/+}, $text) {
        next if $part eq '.';
        if ($part eq '..') {
            return if $absolute || $named;
            pop @parts;
            next;
        }
        $named = 1;
        push @parts, $part;
    }
    return '/' . join('/', @parts);
}

# Entries the walk must never list, and directories it must never enter. The
# state path is resolved as written, like the target guard does.
sub protected_paths {
    my ($home, $physical_home, $roots, $root_entries) = @_;
    my (undef, $root_physical, $root_effective) = @$roots;
    my $state_home = $ENV{XDG_STATE_HOME} || "$home/.local/state";
    my $state = File::Spec->rel2abs($state_home) . '/envmaker';
    my (%protected, %pruned);
    $protected{$_} = 1 for @$root_entries, $root_physical, $root_effective;
    $pruned{$_} = 1 for $root_physical, $root_effective;
    for my $path ($state, "$physical_home/.envmaker-lock", "$physical_home/.envmaker-owner.json") {
        my ($entries, $final, $error) = trace($path);
        defined $error and stop(2, "Incomplete scan: cannot resolve envmaker's state path $path: $error");
        $protected{$_} = 1 for @$entries, $final;
        $pruned{$final} = 1 if $path eq $state;
    }
    return (\%protected, \%pruned);
}

# Mount identity of an open directory: on Linux the mount id from
# /proc/self/fdinfo (a bind mount keeps the device number but gets its own
# mount), elsewhere the device number (each mount has its own device there).
sub mount_of {
    my ($handle) = @_;
    my @stat = stat $handle;
    @stat or return (undef, "cannot inspect: $!");
    return ("device $stat[0]") if $^O ne 'linux';
    my $info;
    open $info, '<', "$FDINFO/" . fileno($handle) or return (undef, "cannot read its mount id: $!");
    while (my $line = <$info>) {
        return ("mount $1") if $line =~ /^mnt_id:\s*(\d+)\s*$/;
    }
    return (undef, 'cannot read its mount id');
}

# Mount identity of the current directory.
sub current_mount {
    my $handle;
    sysopen $handle, '.', O_RDONLY | O_DIRECTORY or return (undef, "cannot open the current directory: $!");
    return mount_of($handle);
}

sub lstat_entry {
    my ($name) = @_;
    return Time::HiRes::lstat($name);
}

sub identity { return "$_[0]:$_[1]"; }

# Enters the child directory NAME of the current directory without following a
# symlink, only if it is still the entry inspected as EXPECTED (device:inode)
# and the opened directory is on MOUNT. Returns undef on success, 'vanished',
# 'mount point', or an error text.
sub enter_directory {
    my ($name, $expected, $mount) = @_;
    my $handle;
    if (!sysopen $handle, $name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) {
        return 'vanished' if $! == ENOENT;
        # A symlink or non-directory now in its place: never follow it.
        return 'changed during the scan' if $! == ELOOP || $! == ENOTDIR;
        return "cannot open: $!";
    }
    my @opened = stat $handle;
    @opened && identity(@opened) eq $expected or return 'changed during the scan';
    my ($opened_mount, $error) = mount_of($handle);
    defined $opened_mount or return $error;
    $opened_mount eq $mount or return 'mount point';
    chdir $handle or return "cannot enter: $!";
    close $handle;
    my @here = stat '.';
    @here && identity(@here) eq $expected or return 'changed during the scan';
    return undef;
}

sub read_names {
    my ($physical) = @_;
    my $handle;
    opendir $handle, '.' or return (undef, "cannot read $physical: $!");
    my @names;
    while (1) {
        $! = 0;
        my $name = readdir $handle;
        if (!defined $name) {
            return (undef, "cannot read $physical: $!") if $!;
            last;
        }
        push @names, $name unless $name eq '.' || $name eq '..';
    }
    closedir $handle;
    return ([ sort @names ]);
}

sub scan {
    my ($home, $configured, $resolved_root) = @_;
    my ($display, $physical_home, $home_id, $device) = home_paths($home);
    my ($roots, $root_entries, $checkout_ids) = roots($configured, $resolved_root, $physical_home, $display);
    my $under_root = sub {
        my ($path) = @_;
        return scalar grep { $path eq $_ || below($path, $_) } @$roots;
    };
    my ($protected, $pruned) = protected_paths($home, $physical_home, $roots, $root_entries);
    my (@records, @errors, @unclassified, $home_mount);
    my $prefix = $display eq '/' ? '' : $display;

    my $walk;
    $walk = sub {
        my ($relative, $physical, $directory_id) = @_;
        my ($names, $error) = read_names($physical);
        if (!$names) { push @errors, $error; return; }
        for my $name (@$names) {
            my $child = child_path($physical, $name);
            my $child_relative = $relative eq '' ? $name : "$relative/$name";
            my @stat = lstat_entry($name);
            if (!@stat) {
                next if $! == ENOENT;    # removed concurrently
                push @errors, "cannot inspect $child: $!";
                next;
            }
            if (S_ISDIR($stat[2])) {
                my $child_id = identity(@stat);
                next if $pruned->{$child} || $checkout_ids->{$child_id} || $stat[0] != $device;
                my $problem = enter_directory($name, $child_id, $home_mount);
                # Mounts are a traversal boundary, checked on the opened directory.
                next if defined $problem && ($problem eq 'vanished' || $problem eq 'mount point');
                if (defined $problem) { push @errors, "cannot enter $child: $problem"; next; }
                $walk->($child_relative, $child, $child_id);
                my @parent = chdir('..') ? stat('.') : ();
                (@parent && identity(@parent) eq $directory_id)
                    or die "envmaker.sh: incomplete scan: $physical changed during the scan\n";
                next;
            }
            next unless S_ISLNK($stat[2]) && !$protected->{$child};
            # Temporary ownership records are published by rename; never touch them.
            next if $relative eq '' && $name =~ /^\.(?:envmaker|dotfiletracker)-owner\./;
            my $text = readlink $name;
            if (!defined $text) {
                next if $! == ENOENT || $! == EINVAL;    # removed or replaced concurrently
                push @errors, "cannot read link $child: $!";
                next;
            }
            my $destination = link_destination($physical, $text);
            if (!defined $destination) {
                # Such a text can lead anywhere, the root included, and
                # nothing short of resolving it shows otherwise.
                push @unclassified, "$prefix/$child_relative -> $text";
                next;
            }
            next unless $under_root->($destination);
            push @records, [ "$home_id:$directory_id:$stat[0]:$stat[1]:$stat[10]",
                "$prefix/$child_relative", $child_relative, $text ];
        }
    };
    chdir $physical_home or stop(2, "Incomplete scan: cannot enter HOME: $!");
    my @here = stat '.';
    @here && identity(@here) eq $home_id or stop(2, 'Incomplete scan: HOME changed during the scan');
    my $mount_error;
    ($home_mount, $mount_error) = current_mount();
    defined $home_mount or stop(2, "Incomplete scan: HOME: $mount_error");
    if (!eval { $walk->('', $physical_home, $home_id); 1 }) {
        print STDERR $@;
        exit 2;
    }
    if (@errors) {
        my $shown = @errors > 10 ? 10 : scalar @errors;
        print STDERR "envmaker.sh: incomplete scan of $display; no link was changed:\n";
        print STDERR "  $_\n" for @errors[0 .. $shown - 1];
        print STDERR '  ... and ' . (@errors - $shown) . " more\n" if @errors > $shown;
    }
    # Every such link is named: each one needs a decision by hand.
    if (@unclassified) {
        print STDERR 'envmaker.sh: ' . scalar(@unclassified) . " link(s) below $display could not be classified;"
            . " no link was listed or changed:\n";
        print STDERR "  $_\n" for sort @unclassified;
        print STDERR "envmaker.sh: ls and del apply only the leading \"..\" components of a relative link text."
            . " They do not resolve any other \"..\" (after a named path component, or anywhere in an absolute text),"
            . " so they cannot tell whether such a link points into the dotfiles root $configured."
            . " Check each link by hand: remove it, or re-create it with a link text without such a \"..\"."
            . " Then run the command again.\n";
    }
    exit 2 if @errors;
    exit 5 if @unclassified;
    binmode STDOUT;
    for my $record (sort { $a->[2] cmp $b->[2] } @records) {
        print join("\0", @$record), "\0";
    }
    close STDOUT or stop(1, "Cannot write link records: $!");
    exit 0;
}

sub read_records {
    my ($file) = @_;
    open my $handle, '<:raw', $file or stop(1, "Cannot read link records $file: $!");
    local $/;
    my $content = <$handle>;
    close $handle;
    $content = '' unless defined $content;
    length $content == 0 || substr($content, -1) eq "\0" or stop(1, 'Truncated link records');
    my @fields = split /\0/, $content, -1;
    pop @fields;
    @fields % $FIELDS == 0 or stop(1, 'Malformed link records');
    my @records;
    push @records, [ splice @fields, 0, $FIELDS ] while @fields;
    return @records;
}

# Rechecks the parent path component by component (no-follow, same identity)
# and the leaf identity, then unlinks relative to the verified parent. An
# unrelated writer can still swap the leaf between the final lstat and unlink;
# the target lock covers envmaker's own writers.
sub remove_one {
    my ($physical_home, $record) = @_;
    my ($identity, $display, $relative, $text) = @$record;
    my ($home_device, $home_ino, $parent_device, $parent_ino, $leaf_id) = split /:/, $identity, 5;
    defined $leaf_id && $relative ne '' && $relative !~ m{(?:^|/)\.\.?(?:/|\z)} && $relative !~ m{^/}
        or return 'invalid link record';
    chdir $physical_home or return "cannot enter HOME: $!";
    my @here = stat '.';
    @here && identity(@here) eq "$home_device:$home_ino" or return 'HOME was replaced';
    my ($home_mount, $mount_error) = current_mount();
    defined $home_mount or return "HOME: $mount_error";
    my @parts = split m{/}, $relative;
    my $leaf = pop @parts;
    for my $part (@parts) {
        my @stat = lstat_entry($part);
        @stat && S_ISDIR($stat[2]) or return "parent component $part is no longer a directory";
        my $problem = enter_directory($part, identity(@stat), $home_mount);
        return "parent component $part is a mount point" if defined $problem && $problem eq 'mount point';
        return "parent component $part $problem" if defined $problem;
    }
    @here = stat '.';
    @here && identity(@here) eq "$parent_device:$parent_ino" or return 'parent directory was replaced';
    my @stat = lstat_entry($leaf);
    @stat or return $! == ENOENT ? 'link disappeared' : "cannot inspect link: $!";
    S_ISLNK($stat[2]) && "$stat[0]:$stat[1]:$stat[10]" eq $leaf_id or return 'link was replaced';
    my $current = readlink $leaf;
    defined $current && $current eq $text or return 'link target changed';
    unlink $leaf or return "cannot unlink: $!";
    return undef;
}

sub remove_all {
    my ($home, $file) = @_;
    my (undef, $physical_home) = home_paths($home);
    my @records = read_records($file);
    my @removed;
    for my $record (@records) {
        my $problem = remove_one($physical_home, $record);
        if (defined $problem) {
            print STDERR "envmaker.sh: del stopped at $record->[1]: $problem; it and later links were left in place.\n";
            print STDERR 'envmaker.sh: removed ' . scalar(@removed) . ' of ' . scalar(@records) . " link(s) before stopping"
                . (@removed ? ":\n" : ".\n");
            print STDERR "  $_\n" for @removed;
            exit 4;
        }
        push @removed, $record->[1];
        print "Unlinked $record->[1]\n";
    }
    print 'Removed ' . scalar(@removed) . " managed link(s).\n";
    exit 0;
}

my ($action, @arguments) = @ARGV;
if (!defined $action || $action eq '--help' || $action eq '-h') {
    usage();
    exit(defined $action ? 0 : 1);
}
if ($action eq 'scan' && @arguments == 3) { scan(@arguments); }
elsif ($action eq 'unlink' && @arguments == 2) { remove_all(@arguments); }
else { usage(); exit 1; }
