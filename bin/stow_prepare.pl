#!/usr/bin/env perl
# Prepare the target of one legacy GNU Stow call that runs with --no-folding.
# Shared by envmaker.sh execstow and util/add-zsh-completion.sh; both callers
# hold the target guard. Run through bin/stow_bridge.sh (dft_prepare_legacy_stow)
# so Stow's own interpreter and library decide which package paths Stow visits.
#
# The walk follows the package tree top-down, skips every path Stow ignores and
# only descends into a target directory that is a real directory, verified by
# device and inode after entering it. All target operations use names relative
# to that verified directory, so nothing is read or changed through a symlink
# that the walk did not accept. For each package directory:
#   - a directory symlink that resolves (physically, as the kernel follows it)
#     inside the repository but outside the current Stow directory is replaced
#     by a real directory of per-entry links, as Stow would unfold it: the
#     same link texts, and the directory mode Stow's own mkdir gives (0777
#     minus the umask, so the owner can always add links). It stays 0700
#     until it is complete;
#   - any other symlink, a regular file or a missing path is left for Stow,
#     and the walk does not descend below it;
#   - with --create-dirs, a missing directory is created (the "stow" command);
#   - with --backup, a regular file where a package file belongs is moved
#     aside to NAME.orig (or NAME.orig.N).
# An inspection or replacement failure exits 1 so the caller stops before Stow.
use strict;
use warnings;
use Cwd ();
use Errno qw(EEXIST ENOENT ENOTDIR EPERM EXDEV);
use Fcntl qw(S_ISDIR S_ISLNK S_ISREG S_IMODE);
use File::Basename ();
use lib File::Basename::dirname(__FILE__);
use Envmaker::StowRuntime qw(load_stow);

my $usage = <<'EOF';
Usage: stow_prepare.pl STOW_EXEC VERSION --repo DIR --stow-dir DIR --target DIR
           [--preview] [--create-dirs] [--backup] [--report FILE] -- PACKAGE...
Internal helper; use bin/stow_bridge.sh (dft_prepare_legacy_stow).
EOF

if (@ARGV == 1 && ($ARGV[0] eq '--help' || $ARGV[0] eq '-h')) {
    print $usage;
    exit 0;
}

$| = 1;    # keep progress lines ordered with errors on stderr
my $bold = $ENV{DFT_BOLD} // '';
my $boldend = $ENV{DFT_BOLDEND} // '';

# Set by unfold while the original fold link is removed and neither a complete
# replacement nor the restored link is in its place: [label, exact link text].
# Every failure in that state reports the link losslessly so it can be
# recreated by hand. fail() itself cleans up nothing at the then uncertain
# target; roll_back may already have removed part of the replacement.
my $removed_link;

# Quote STRING for a POSIX shell as $'...': every byte outside printable ASCII
# (and the quote and backslash) is escaped, so whitespace, a trailing newline
# and non-UTF-8 bytes survive copying from a terminal.
sub shell_quote {
    my ($string) = @_;
    my %escape = ("\n" => '\n', "\t" => '\t', '\\' => '\\\\', "'" => "\\'");
    $string =~ s{([^\x20-\x7e]|[\\'])}{$escape{$1} // sprintf('\\x%02x', ord $1)}ge;
    return "\$'$string'";
}

sub fail {
    print STDERR "Error: $_[0]\n";
    if ($removed_link) {
        my ($label, $text) = @$removed_link;
        print STDERR "Error: the directory symlink $label was already removed and was not restored;"
            . " whatever is at that path now was left as it is\n";
        print STDERR "Error: recreate it once the path is free: ln -s -- "
            . shell_quote($text) . ' ' . shell_quote($label) . "\n";
    }
    exit 1;
}

@ARGV >= 2 or die $usage;
my ($stow_exec, $stow_version) = splice @ARGV, 0, 2;
my %opt = (preview => 0, 'create-dirs' => 0, backup => 0);
my @packages;
while (@ARGV) {
    my $arg = shift @ARGV;
    if ($arg eq '--') {
        @packages = @ARGV;
        last;
    } elsif ($arg =~ /^--(repo|stow-dir|target|report)$/) {
        @ARGV or die $usage;
        $opt{$1} = shift @ARGV;
    } elsif ($arg =~ /^--(preview|create-dirs|backup)$/) {
        $opt{$1} = 1;
    } else {
        die $usage;
    }
}
defined $opt{$_} or die $usage for qw(repo stow-dir target);
@packages or die $usage;
for my $package (@packages) {
    length $package && $package ne '.' && $package ne '..' && $package !~ m{/}
        or fail("invalid package name: $package");
}

load_stow($stow_exec, $stow_version);

# Physical paths: the kernel's view, never a logical cd through "..".
sub physical_directory {
    my ($path) = @_;
    opendir my $dh, $path or fail("cannot open directory $path: $!");
    chdir $dh or fail("cannot enter directory $path: $!");
    my $physical = Cwd::getcwd();
    defined $physical or fail("cannot resolve directory $path: $!");
    return ($physical, $dh);
}

my ($repo) = physical_directory($opt{repo});
my ($stow_dir) = physical_directory($opt{'stow-dir'});
my ($target_root, $root_dh) = physical_directory($opt{target});
my $target_label = $opt{target};
$target_label =~ s{/+$}{} unless $target_label eq '/';

my $stow = Stow->new(dir => $stow_dir, target => $target_root, 'no-folding' => 1);
my ($folded, $backups) = (0, 0);

sub inside {
    my ($path, $root) = @_;
    return substr($path, 0, length($root) + 1) eq "$root/";
}

sub same_node {
    my ($left, $right) = @_;
    return @$left && @$right && $left->[0] == $right->[0] && $left->[1] == $right->[1];
}

# Enter child NAME of the current (verified) directory. NAME must be the real
# directory described by EXPECTED (lstat result); verified after entering.
sub enter_directory {
    my ($name, $expected, $label) = @_;
    opendir my $dh, $name or fail("cannot open directory $label: $!");
    chdir $dh or fail("cannot enter directory $label: $!");
    my @now = stat '.';
    same_node(\@now, $expected)
        or fail("$label changed during inspection; stopped before Stow");
    return $dh;
}

sub return_to {
    my ($dh, $label) = @_;
    chdir $dh or fail("cannot return to directory $label: $!");
}

# Classify a directory symlink NAME in the current directory. Returns undef
# when it is not an eligible foreign fold, else (link text, physical source
# path, source entries, source permission bits).
sub foreign_fold {
    my ($name, $label, $parent_dh, $parent_label) = @_;
    my $text = readlink $name;
    defined $text or fail("cannot read the symlink $label: $!");
    my @st = stat $name;
    unless (@st) {
        # A dangling link is confirmed not to be a directory; Stow decides.
        # Any other error (permission, loop) is an inspection failure.
        return if $! == ENOENT || $! == ENOTDIR;
        fail("cannot inspect the symlink $label: $!");
    }
    return unless S_ISDIR($st[2]);
    # Enter the directory the way the kernel follows the link and read its
    # physical path there; a logical path with ".." could name another one.
    chdir $name or fail("cannot inspect the symlink $label: $!");
    my @entered = stat '.';
    same_node(\@entered, \@st) or fail("$label changed during inspection; stopped before Stow");
    my $source = Cwd::getcwd();
    defined $source or fail("cannot resolve the symlink $label: $!");
    my @entries;
    my $eligible = inside($source, $repo)
        && $source ne $stow_dir && !inside($source, $stow_dir);
    if ($eligible) {
        opendir my $source_dh, '.' or fail("cannot list $source for $label: $!");
        @entries = sort grep { $_ ne '.' && $_ ne '..' } readdir $source_dh;
        closedir $source_dh;
    }
    return_to($parent_dh, $parent_label);
    return unless $eligible;
    return ($text, $source, \@entries);
}

# Try to undo a partly built replacement: remove the links this run created,
# remove the then empty directory and put the original link back. Without a
# directory handle (the new directory could not be created, opened or
# entered) nothing is removed and only the restore is tried. Each link is
# checked for the text this run wrote, but the unlink that follows acts on the
# name: a writer that ignores the target lock can put a link with the same
# text there before the check, or any non-directory entry after it, and that
# entry is removed. rmdir likewise removes any empty directory at the name
# (a documented limit). A failed return to the parent stops at once; after any
# other problem the link is not put back. fail() then reports its exact text
# (see $removed_link).
sub roll_back {
    my ($name, $text, $made, $dir_dh, $parent_dh, $label, $reason) = @_;
    my @problems;
    if ($dir_dh) {
        for my $entry (@$made) {
            my ($entry_name, $entry_text) = @$entry;
            my $current = readlink $entry_name;
            if (defined $current && $current eq $entry_text) {
                unlink $entry_name or push @problems, "cannot remove $label/$entry_name: $!";
            } else {
                push @problems, "$label/$entry_name changed; kept";
            }
        }
        return_to($parent_dh, "the parent of $label");
        if (!rmdir $name) {
            push @problems, "cannot remove the partial directory $label: $!";
        }
    }
    if (!@problems) {
        if (symlink $text, $name) {
            undef $removed_link;
        } else {
            push @problems, "cannot restore $label: $!";
        }
    }
    fail(join '; ', $reason, @problems);
}

sub unfold {
    my ($name, $link_stat, $label, $parent_dh, $text, $source, $entries) = @_;
    print "Unfolding directory symlink $bold$label$boldend (owned by $source) into a real directory\n";

    # Recheck right before the replacement: same link inode, same exact text.
    # The unlink below still acts on the name: a non-directory entry put there
    # after the recheck by a writer that ignores the target lock is removed
    # instead, and a directory put there makes unlink fail before the link is
    # recorded as removed.
    my @now = lstat $name;
    my $now_text = readlink $name;
    (@now && S_ISLNK($now[2]) && same_node(\@now, $link_stat)
        && defined $now_text && $now_text eq $text)
        or fail("$label changed during inspection; it was left unchanged");

    unlink $name or fail("cannot remove the directory symlink $label: $!");
    # From here until the replacement is complete or the link is restored,
    # every failure reports the original link (see fail). The four checks below
    # that detect a concurrent change do not roll back: name-based cleanup
    # cannot prove that it still acts on the entries this run created.
    $removed_link = [$label, $text];
    # mkdir refuses any entry that appeared meanwhile. Private until complete.
    mkdir $name, 0700
        or roll_back($name, $text, [], undef, $parent_dh, $label, "cannot create the directory $label: $!");
    my @created = lstat $name;
    (@created && S_ISDIR($created[2]))
        or fail("$label changed during replacement: the directory it just created is no longer there; stopped before Stow");
    opendir my $dir_dh, $name
        or roll_back($name, $text, [], undef, $parent_dh, $label, "cannot open the new directory $label: $!");
    chdir $dir_dh
        or roll_back($name, $text, [], undef, $parent_dh, $label, "cannot enter the new directory $label: $!");
    my @entered = stat '.';
    same_node(\@entered, \@created)
        or fail("$label changed during replacement: the entered directory is not the new one; stopped before Stow");

    my @made;
    for my $entry (@$entries) {
        # One level deeper than the folded link, so one more "../".
        my $entry_text = $text =~ m{^/} ? "$text/$entry" : "../$text/$entry";
        symlink $entry_text, $entry
            or roll_back($name, $text, \@made, $dir_dh, $parent_dh, $label,
                         "cannot link $entry into $label: $!");
        push @made, [$entry, $entry_text];
    }
    # Publish with the mode Stow's own mkdir would give, never the source's
    # bits: a read-only source must not make the home directory read-only.
    my $mode = 0777 & ~umask;
    chmod $mode, '.'
        or roll_back($name, $text, \@made, $dir_dh, $parent_dh, $label, "cannot set the mode of $label: $!");
    my @final = stat '.';
    (@final && S_IMODE($final[2]) == $mode)
        or roll_back($name, $text, \@made, $dir_dh, $parent_dh, $label, "$label did not get its mode");
    for my $entry (@made) {
        my $current = readlink $entry->[0];
        defined $current && $current eq $entry->[1]
            or fail("$label/$entry->[0] changed during replacement: the new link was replaced or removed; stopped before Stow");
    }
    return_to($parent_dh, "the parent of $label");
    my @installed = lstat $name;
    (@installed && S_ISDIR($installed[2]) && same_node(\@installed, \@created))
        or fail("$label changed during replacement: the completed directory is no longer there; stopped before Stow");
    undef $removed_link;
    return \@installed;
}

sub next_backup_name {
    my ($name, $label) = @_;
    my $candidate = "$name.orig";
    my $suffix = 1;
    while (1) {
        my @st = lstat $candidate;
        if (!@st) {
            return $candidate if $! == ENOENT;
            fail("cannot inspect $label backup name $candidate: $!");
        }
        $candidate = "$name.orig." . $suffix++;
    }
}

sub back_up {
    my ($name, $file_stat, $label) = @_;
    my $backup = next_backup_name($name, $label);
    my $backup_label = $label;
    $backup_label =~ s{[^/]*$}{$backup};
    $backups++;
    if ($opt{preview}) {
        print "Would back up existing file $bold$label$boldend to $bold$backup_label$boldend\n";
        return;
    }
    print "Backing up existing file $bold$label$boldend to $bold$backup_label$boldend\n";
    # link() refuses an existing backup name; rename() is the fallback for
    # file systems without hard links, after the name was found free.
    if (link $name, $backup) {
        my @copy = lstat $backup;
        same_node(\@copy, $file_stat)
            or fail("$label changed during the backup; both $label and $backup_label were kept");
        unlink $name or fail("cannot remove $label after linking its backup: $!");
    } elsif ($! == EPERM || $! == EXDEV || $!{EOPNOTSUPP} || $!{ENOTSUP} || $!{EMLINK}) {
        rename $name, $backup or fail("cannot back up $label: $!");
    } else {
        fail("cannot back up $label: $!");
    }
}

sub walk {
    my ($package, $package_dir, $rel, $dir_dh, $dir_label) = @_;
    opendir my $pdh, $package_dir or fail("cannot read package directory $package_dir: $!");
    my @nodes = sort grep { $_ ne '.' && $_ ne '..' } readdir $pdh;
    closedir $pdh;
    for my $node (@nodes) {
        my $node_rel = length $rel ? "$rel/$node" : $node;
        next if $stow->ignore($stow_dir, $package, $node_rel);
        my $package_node = "$package_dir/$node";
        my @package_stat = lstat $package_node;
        @package_stat or fail("cannot inspect package entry $package_node: $!");
        my $label = "$dir_label/$node";
        if (S_ISDIR($package_stat[2])) {
            directory_node($package, $package_node, $node_rel, $node, $dir_dh, $dir_label, $label);
        } elsif ($opt{backup}) {
            file_node($node, \@package_stat, $label);
        }
    }
}

sub directory_node {
    my ($package, $package_node, $node_rel, $name, $parent_dh, $parent_label, $label) = @_;
    for my $attempt (1, 2) {
        my @st = lstat $name;
        if (!@st) {
            $! == ENOENT or fail("cannot inspect $label: $!");
            # Stow creates missing directories itself; "stow" creates them first.
            return unless $opt{'create-dirs'} && !$opt{preview};
            if (!mkdir $name, 0777) {
                next if $! == EEXIST && $attempt == 1;
                fail("cannot create the directory $label: $!");
            }
            @st = lstat $name;
            (@st && S_ISDIR($st[2])) or fail("$label changed during creation; stopped before Stow");
        } elsif (S_ISLNK($st[2])) {
            my ($text, $source, $entries) = foreign_fold($name, $label, $parent_dh, $parent_label);
            # Not a foreign fold: leave it to Stow and never descend through it.
            return unless defined $text;
            $folded++;
            if ($opt{preview}) {
                print "Would unfold directory symlink $bold$label$boldend (owned by $source) into a real directory\n";
                return;
            }
            @st = @{ unfold($name, \@st, $label, $parent_dh, $text, $source, $entries) };
        } elsif (!S_ISDIR($st[2])) {
            return;
        }
        my $child_dh = enter_directory($name, \@st, $label);
        walk($package, $package_node, $node_rel, $child_dh, $label);
        return_to($parent_dh, $parent_label);
        return;
    }
}

sub file_node {
    my ($name, $package_stat, $label) = @_;
    my @st = lstat $name;
    if (!@st) {
        $! == ENOENT or fail("cannot inspect $label: $!");
        return;
    }
    return unless S_ISREG($st[2]);
    return if same_node(\@st, $package_stat);
    back_up($name, \@st, $label);
}

for my $package (@packages) {
    my $package_dir = "$stow_dir/$package";
    my @st = lstat $package_dir;
    (@st && S_ISDIR($st[2])) or fail("package directory not found: $package_dir");
    return_to($root_dh, $target_label);
    walk($package, $package_dir, '', $root_dh, $target_label);
}

if (defined $opt{report}) {
    open my $fh, '>', $opt{report} or fail("cannot write report $opt{report}: $!");
    print {$fh} "folded=$folded\nbackups=$backups\n";
    close $fh or fail("cannot write report $opt{report}: $!");
}
exit 0;
