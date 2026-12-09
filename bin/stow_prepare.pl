#!/usr/bin/env perl
# Prepare the target of one legacy GNU Stow call that runs with --no-folding.
# Shared by envmaker.sh execstow and util/add-zsh-completion.sh; both callers
# hold the target guard. Run through bin/stow_bridge.sh (dft_prepare_legacy_stow)
# so Stow's own interpreter and library decide which package paths Stow visits.
#
# Stow's settings come from the installed Stow CLI's own option processing,
# run in --stow-dir with the arguments of the real call: it reads ~/.stowrc,
# ./.stowrc and STOW_DIR as that call does, so the walk honors the same
# --ignore patterns, --dotfiles name mapping and Stow directory.
#
# The walk follows the package tree top-down, skips every path Stow ignores and
# only descends into a target directory that is a real directory, verified by
# device and inode after entering it. All target operations use names relative
# to that verified directory, so nothing is read or changed through a symlink
# that the walk did not accept. For each package directory:
#   - a directory symlink that resolves (physically, as the kernel follows it)
#     inside the repository but outside the current Stow directory is replaced
#     by a real directory of per-entry links, as Stow would unfold it: the
#     same link texts, one link for every entry the fold exposes (so every
#     path reachable through the fold stays reachable), and the directory mode
#     Stow's own mkdir gives (0777 minus the umask, so the owner can always add
#     links). It stays 0700 until it is complete;
#   - any other symlink, a regular file or a missing path is left for Stow,
#     and the walk does not descend below it;
#   - with --create-dirs, a missing directory is created (the "stow" command);
#   - with --backup, a regular file where a package file belongs is moved
#     aside to NAME.orig (or NAME.orig.N).
# An inspection or replacement failure exits 1 so the caller stops before Stow.
#
# --check stow|restow is the conflict check that envmaker.sh execstow runs for
# each part before it changes that part. It changes nothing. It runs the walk
# in preview mode, keeping track of the target as the preparation would leave
# it (each backup frees its file's name and occupies the backup name), and
# then plans the part's Stow call with Stow's own planner and the same options
# as the real call. The pending preparation goes into that plan first: an
# unfold as the unlink, mkdir and per-entry links Stow plans when it unfolds a
# tree itself, and a backup as a vacated name plus an occupied backup name.
# Every conflict is printed in Stow's format to stderr, and the report gets
# conflicts=N.
use strict;
use warnings;
use Cwd ();
use Errno qw(EEXIST ENOENT ENOTDIR);
use Fcntl qw(S_ISDIR S_ISLNK S_ISREG S_IMODE);
use File::Basename ();
use lib File::Basename::dirname(__FILE__);
use Envmaker::StowRuntime qw(load_stow);

my $usage = <<'EOF';
Usage: stow_prepare.pl STOW_EXEC VERSION --repo DIR --stow-dir DIR --target DIR
           [--preview] [--create-dirs] [--backup] [--report FILE] -- PACKAGE...
       stow_prepare.pl STOW_EXEC VERSION --check stow|restow --repo DIR --stow-dir DIR
           --target DIR [--backup] [--report FILE] -- PACKAGE...
Internal helper; use bin/stow_bridge.sh (dft_prepare_legacy_stow or
dft_check_legacy_stow). --stow-dir is the directory the real Stow call runs in.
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
    } elsif ($arg =~ /^--(repo|stow-dir|target|report|check)$/) {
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
if (defined $opt{check}) {
    $opt{check} =~ /^(?:stow|restow)$/ or die $usage;
    $opt{preview} = 1;    # the check never changes anything
}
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
# The installed CLI's own option processing, in the directory of the real
# call and with its arguments: ~/.stowrc, ./.stowrc and STOW_DIR count as there.
my ($part_dir) = physical_directory($opt{'stow-dir'});
my ($cli_options, $to_unstow, $to_stow);
{
    local @ARGV = ('--no-folding', "--target=$opt{target}",
                   defined $opt{check} ? ('--simulate', "--$opt{check}") : ('--stow'), @packages);
    my $parsed = eval {
        ($cli_options, $to_unstow, $to_stow) = Envmaker::InstalledStow::process_options();
        1;
    };
    unless ($parsed) {
        my $error = $@ || 'unknown error';
        chomp $error;
        fail("cannot read the Stow options of $opt{'stow-dir'}: $error");
    }
}
my ($stow_dir) = physical_directory($cli_options->{dir});
my ($target_root, $root_dh) = physical_directory($opt{target});
my $target_label = $opt{target};
$target_label =~ s{/+$}{} unless $target_label eq '/';
my %stow_settings = (%$cli_options, verbose => 0, dir => $stow_dir, target => $target_root);
# Answers which package paths Stow ignores, with the real call's settings.
my $stow = Stow->new(%stow_settings);
return_to($root_dh, $target_label);
my $dotfiles = $cli_options->{dotfiles};
my ($folded, $backups) = (0, 0);
# Preview only: the target as the preparation would leave it, by path relative
# to the target: 'absent' for a file moved aside, 'file' for its backup name.
# Paths not listed are as on disk. Pending unfolds as [path, exact link text,
# entries], in walk order (parents first), each once: a later package of the
# same call finds that directory already unfolded (%unfolded) in the real walk.
my (%virtual, @pending_unfolds, %unfolded);
# Preview only: [package, source, destination] for each backup in walk order.
my @pending_backups;
my $current_package;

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

# The target name of package entry NODE: with --dotfiles, Stow maps a leading
# "dot-" to ".".
sub target_name {
    my ($node) = @_;
    return $dotfiles ? Stow::Util::adjust_dotfile($node) : $node;
}

# Classify a directory symlink NAME in the current directory. Returns undef when it is not an eligible foreign fold, else (link
# text, physical source path, source entries).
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
    my ($source, $entries) = fold_source($name, \@st, $label, $parent_dh, $parent_label);
    return unless defined $source;
    return ($text, $source, $entries);
}

# Enter the directory PATH the way the kernel follows it (ST is its stat
# result) and read its physical path there; a logical path with ".." could
# name another one. Returns (physical path, sorted entries) when it is a
# foreign fold source: inside the repository, outside the current Stow
# directory. Returns to the parent directory in every case. The entries are
# all entries of the source: converting a fold never removes access to a path
# it exposed, whatever the running call ignores.
sub fold_source {
    my ($path, $st, $label, $parent_dh, $parent_label) = @_;
    chdir $path or fail("cannot inspect the symlink $label: $!");
    my @entered = stat '.';
    same_node(\@entered, $st) or fail("$label changed during inspection; stopped before Stow");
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
    return ($source, \@entries);
}

# The link text unfold gives ENTRY of a fold with link TEXT: one level deeper
# than the folded link, so one more "../" (an absolute text just gets the entry).
sub entry_text {
    my ($text, $entry) = @_;
    return $text =~ m{^/} ? "$text/$entry" : "../$text/$entry";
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
        my $entry_text = entry_text($text, $entry);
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

# Whether target path REL holds an entry. In preview, a pending backup has
# vacated or occupied some names; every other path is as on disk (NAME in the
# current directory). Returns (exists, true when known only from the preview).
sub occupied {
    my ($name, $rel, $label) = @_;
    if ($opt{preview} && defined $virtual{$rel}) {
        return ($virtual{$rel} eq 'file', 1);
    }
    my @st = lstat $name;
    return (1, 0) if @st;
    $! == ENOENT or fail("cannot inspect $label: $!");
    return (0, 0);
}

sub next_backup_name {
    my ($name, $rel, $label) = @_;
    my $suffix = '.orig';
    my $number = 1;
    while (1) {
        my ($taken) = occupied("$name$suffix", "$rel$suffix", "$label backup name $name$suffix");
        return $suffix unless $taken;
        $suffix = '.orig.' . $number++;
    }
}

sub back_up {
    my ($name, $file_stat, $label, $rel) = @_;
    my $suffix = next_backup_name($name, $rel, $label);
    my $backup = "$name$suffix";
    my $backup_label = "$label$suffix";
    $backups++;
    if ($opt{preview}) {
        # Check and preview model a successful backup at the same name as
        # the real walk. Testing link support would modify the target.
        $virtual{$rel} = 'absent';
        $virtual{"$rel$suffix"} = 'file';
        push @pending_backups, [$current_package, $rel, "$rel$suffix"];
        print "Would back up existing file $bold$label$boldend to $bold$backup_label$boldend\n"
            unless defined $opt{check};
        return;
    }
    print "Backing up existing file $bold$label$boldend to $bold$backup_label$boldend\n";
    # link() refuses an occupied backup name. A plain rename would overwrite
    # an entry that arrived after next_backup_name checked the destination.
    link($name, $backup) or fail("cannot hard-link $label to $backup_label: $!. To retry, move the conflict aside.");
    my @copy = lstat $backup;
    same_node(\@copy, $file_stat)
        or fail("backup identity changed for $label; inspect $label and $backup_label before retrying");
    my @source = lstat $name;
    same_node(\@source, $file_stat)
        or fail("source changed during the backup of $label; backup retained at $backup_label");
    # The checked parent is held as cwd, but unlink still resolves the leaf.
    unlink $name or fail("cannot remove $label after linking its backup: $!");
}

# Walk the package directory PACKAGE_DIR, whose target directory is REL
# (relative to the target, Stow's names) and the current directory.
sub walk {
    my ($package, $package_dir, $rel, $dir_dh, $dir_label) = @_;
    opendir my $pdh, $package_dir or fail("cannot read package directory $package_dir: $!");
    my @nodes = sort grep { $_ ne '.' && $_ ne '..' } readdir $pdh;
    closedir $pdh;
    for my $node (@nodes) {
        # Stow checks the ignore rules before it maps a dotfile name.
        next if $stow->ignore($stow_dir, $package, length $rel ? "$rel/$node" : $node);
        my $name = target_name($node);
        my $node_rel = length $rel ? "$rel/$name" : $name;
        my $package_node = "$package_dir/$node";
        my @package_stat = lstat $package_node;
        @package_stat or fail("cannot inspect package entry $package_node: $!");
        my $label = "$dir_label/$name";
        if (S_ISDIR($package_stat[2])) {
            directory_node($package, $package_node, $node_rel, $name, $dir_dh, $dir_label, $label);
        } elsif ($opt{backup}) {
            file_node($name, \@package_stat, $label, $node_rel);
        }
    }
}

sub directory_node {
    my ($package, $package_node, $node_rel, $name, $parent_dh, $parent_label, $label) = @_;
    # A file that a pending backup moved here is no directory; Stow decides.
    return if $opt{preview} && ($virtual{$node_rel} // '') eq 'file';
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
            if ($opt{preview}) {
                preview_unfold($package, $package_node, $node_rel, $label, $text, $source, $entries,
                               $parent_dh, $parent_label);
                return;
            }
            $folded++;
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
    my ($name, $package_stat, $label, $node_rel) = @_;
    if ($opt{preview} && defined $virtual{$node_rel}) {
        # Vacated: nothing to move. Occupied by a file a pending backup moved
        # here: the real walk finds that file and moves it aside again.
        back_up($name, undef, $label, $node_rel) if $virtual{$node_rel} eq 'file';
        return;
    }
    my @st = lstat $name;
    if (!@st) {
        $! == ENOENT or fail("cannot inspect $label: $!");
        return;
    }
    return unless S_ISREG($st[2]);
    return if same_node(\@st, $package_stat);
    back_up($name, \@st, $label, $node_rel);
}

# Preview of the unfold at REL: announce and record it, then follow the
# package below it the way the real walk does after the replacement. There,
# every target entry is a link that the unfold made (its text plus the entry
# name). Below a package directory, such a link is unfolded in turn when it
# resolves to another foreign fold source, so the preview records that as
# well. Missing entries, other links and files are left to Stow, as in the
# real walk. Nothing below an unfolded directory is backed up, because every
# entry there is a link. A directory that an earlier package of the same call
# already unfolds is recorded once; the walk still follows this package below
# it, as the real walk does in the real directory. Nothing is changed.
sub preview_unfold {
    my ($package, $package_dir, $rel, $label, $text, $source, $entries, $parent_dh, $parent_label) = @_;
    if (!$unfolded{$rel}++) {
        $folded++;
        print "Would unfold directory symlink $bold$label$boldend (owned by $source) into a real directory\n"
            unless defined $opt{check};
        push @pending_unfolds, [$rel, $text, $entries];
    }
    my %entry = map { $_ => 1 } @$entries;
    opendir my $pdh, $package_dir or fail("cannot read package directory $package_dir: $!");
    my @nodes = sort grep { $_ ne '.' && $_ ne '..' } readdir $pdh;
    closedir $pdh;
    for my $node (@nodes) {
        my $name = target_name($node);
        next unless $entry{$name};
        next if $stow->ignore($stow_dir, $package, "$rel/$node");
        my $node_rel = "$rel/$name";
        my $package_node = "$package_dir/$node";
        my @package_stat = lstat $package_node;
        @package_stat or fail("cannot inspect package entry $package_node: $!");
        next unless S_ISDIR($package_stat[2]);
        my $node_label = "$label/$name";
        my @st = stat "$source/$name";
        unless (@st) {
            # A dangling entry is not a directory; Stow decides.
            next if $! == ENOENT || $! == ENOTDIR;
            fail("cannot inspect the symlink $node_label: $!");
        }
        next unless S_ISDIR($st[2]);
        my ($nested_source, $nested_entries)
            = fold_source("$source/$name", \@st, $node_label, $parent_dh, $parent_label);
        next unless defined $nested_source;
        preview_unfold($package, $package_node, $node_rel, $node_label, entry_text($text, $name),
                       $nested_source, $nested_entries, $parent_dh, $parent_label);
    }
}

# Walk the packages of the call: the preparation, or its preview.
sub prepare {
    for my $package (@$to_stow) {
        my $package_dir = "$stow_dir/$package";
        my @st = lstat $package_dir;
        (@st && S_ISDIR($st[2])) or fail("package directory not found: $package_dir");
        return_to($root_dh, $target_label);
        $current_package = $package;
        walk($package, $package_dir, '', $root_dh, $target_label);
    }
    return_to($root_dh, $target_label);
}

# Stow's planner, told about the pending backups: a vacated name no longer
# exists for it and an occupied backup name holds a regular file, unless a
# planned task says otherwise. Everything else is Stow's own logic.
{
    package Envmaker::StowCheck;
    our @ISA;
    sub is_a_node {
        my ($self, $path) = @_;
        my $state = $self->{envmaker_virtual}{$path};
        if (defined $state && !$self->link_task_action($path) && !$self->dir_task_action($path)) {
            return $state eq 'file' ? 1 : 0;
        }
        return $self->SUPER::is_a_node($path);
    }
}

# Plan a pending unfold the way Stow plans its own (Stow::stow_node): unlink
# the folded link, create the directory, link every entry. A nested unfold
# replaces an entry link that its parent's unfold just planned.
sub plan_pending_unfold {
    my ($check, $rel, $text, $entries) = @_;
    $check->do_unlink($rel) unless $check->link_task_action($rel) eq 'remove';
    $check->do_mkdir($rel);
    for my $entry (@$entries) {
        my $path = "$rel/$entry";
        next if $check->link_task_action($path) eq 'create' || $check->dir_task_action($path) eq 'create';
        $check->do_link(entry_text($text, $entry), $path);
    }
}

# The rc files are relative to the invocation directory. Ignore lists are
# relative to the resolved package directory or HOME, with local taking
# precedence over global (including when Stow unstows during restow).
sub settings_inputs {
    my @inputs = ("$part_dir/.stowrc");
    if (defined $ENV{HOME}) {
        my $rc = "$ENV{HOME}/.stowrc";
        push @inputs, $rc =~ m{^/} ? $rc : "$part_dir/$rc";
    }
    my %packages = map { $_ => 1 } @$to_stow, @$to_unstow;
    my @local = map { "$stow_dir/$_/.stow-local-ignore" } sort keys %packages;
    push @inputs, @local;
    if (grep { !-e $_ } @local) {
        my $global = Stow::Util::join_paths($ENV{HOME} // '', '.stow-global-ignore');
        push @inputs, $global =~ m{^/} ? $global : "$target_root/$global";
    }
    return @inputs;
}

# Resolve directory components before following each leaf link. A backup
# handles regular files, so only leaf names can gain or lose settings.
# Keep the last name even if it is missing: a backup can create it.
sub settings_chain {
    my ($path) = @_;
    my (@chain, %seen);
    while ($path =~ m{\A(.*)/([^/]+)\z}s) {
        my ($parent, $name) = ($1 || '/', $2);
        $parent = Cwd::abs_path($parent);
        last unless defined $parent && -d $parent;
        my $leaf = $parent eq '/' ? "/$name" : "$parent/$name";
        last if $seen{$leaf}++;
        push @chain, $leaf;
        my $link = readlink $leaf;
        last unless defined $link;
        $path = $link =~ m{^/} ? $link : "$parent/$link";
    }
    return @chain;
}

# Report each affected backup once, even when several inputs share its path.
sub check_settings_backups {
    my ($found) = @_;
    return unless @pending_backups;
    my %settings;
    for my $input (settings_inputs()) {
        $settings{$_} //= $input for settings_chain($input);
    }
    my $prefix = $target_root eq '/' ? '' : $target_root;
    for my $backup (@pending_backups) {
        my ($package, $source, $destination) = @$backup;
        my $input = $settings{"$prefix/$source"} // $settings{"$prefix/$destination"};
        next unless defined $input;
        push @{ $found->{stow}{$package} },
            "backing up existing target $source to $destination would change the Stow settings read through $input";
    }
}

# The --check run: returns the number of conflicts it printed.
sub check {
    @Envmaker::StowCheck::ISA = ('Stow');
    prepare();
    my %found;
    my $planned = eval {
        # Stow's own warnings, such as an ignored absolute symlink, belong to
        # the real call, which prints them.
        local $SIG{__WARN__} = sub { };
        my $check = Envmaker::StowCheck->new(%stow_settings, simulate => 1);
        $check->within_target_do(sub { plan_pending_unfold($check, @$_) for @pending_unfolds; });
        $check->{envmaker_virtual} = \%virtual;
        $check->plan_unstow(@$to_unstow);
        $check->plan_stow(@$to_stow);
        %found = $check->get_conflicts;
        1;
    };
    unless ($planned) {
        my $error = $@ || 'unknown error';
        chomp $error;
        fail("cannot check $opt{'stow-dir'} for conflicts: $error");
    }
    check_settings_backups(\%found);
    return_to($root_dh, $target_label);
    my $conflicts = 0;
    for my $action ('unstow', 'stow') {
        next unless $found{$action};
        for my $package (sort keys %{ $found{$action} }) {
            print STDERR "WARNING! ${action}ing $package in $opt{'stow-dir'} would cause conflicts:\n";
            for my $message (sort @{ $found{$action}{$package} }) {
                print STDERR "  * $message\n";
                $conflicts++;
            }
        }
    }
    return $conflicts;
}

my $conflicts;
if (defined $opt{check}) {
    $conflicts = check();
} else {
    prepare();
}

if (defined $opt{report}) {
    open my $fh, '>', $opt{report} or fail("cannot write report $opt{report}: $!");
    print {$fh} defined $conflicts ? "conflicts=$conflicts\n" : "folded=$folded\nbackups=$backups\n";
    close $fh or fail("cannot write report $opt{report}: $!");
}
exit 0;
