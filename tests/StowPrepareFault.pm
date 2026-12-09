package StowPrepareFault;
# Test-only fault injection for bin/stow_prepare.pl. tests/envmaker_regression.sh
# loads it with PERL5OPT="-I<tests> -MStowPrepareFault" and selects one fault:
#   DFT_PREPARE_FAULT       swap-before-recheck | directory-before-mkdir |
#                           entry-link-fails | directory-before-restore |
#                           file-after-mkdir | swap-before-open |
#                           entry-changed | moved-before-return |
#                           backup-unavailable | backup-occupied |
#                           backup-source-replaced
#   DFT_PREPARE_FAULT_NAME  leaf name in its parent
#   DFT_PREPARE_FAULT_SWAP  new link text for swap-before-recheck
# The overrides are installed only when the running program is stow_prepare.pl
# preparing a target, so Stow and every other Perl program started with the
# same environment are unaffected. The --check preflight of execstow is left
# alone as well: it changes nothing, and it plans with Stow's own code, whose
# readlink calls would otherwise consume the counted ones.
#
# These four modes simulate another process changing the replacement after
# the original link was removed, one for each check in unfold that detects it:
#   file-after-mkdir     the new directory becomes a regular file
#   swap-before-open     the new directory is moved to NAME.moved and another
#                        directory appears before it is opened
#   entry-changed        the first new entry link gets another link text
#   moved-before-return  the completed directory is moved to NAME.moved and
#                        another directory appears before the final check
use strict;
use warnings;
use Errno ();

my $mode = $ENV{DFT_PREPARE_FAULT} // '';
my $name = $ENV{DFT_PREPARE_FAULT_NAME} // '';
my $swap = $ENV{DFT_PREPARE_FAULT_SWAP} // '';
my %count;

# A directory that appears in the window, with an entry that must survive.
sub plant {
    my ($path) = @_;
    CORE::mkdir($path, 0755) or die "fault: cannot plant $path: $!\n";
    open my $fh, '>', "$path/sentinel" or die "fault: cannot plant sentinel: $!\n";
    print {$fh} "human\n";
    close $fh or die "fault: cannot plant sentinel: $!\n";
}

sub plant_file {
    my ($path) = @_;
    open my $fh, '>', $path or die "fault: cannot plant $path: $!\n";
    print {$fh} "human\n";
    close $fh or die "fault: cannot close $path: $!\n";
}

if ($0 =~ m{(?:\A|/)stow_prepare\.pl\z} && !grep({ $_ eq '--check' } @ARGV)
    && length $mode && length $name) {
    no warnings 'once';
    if ($mode =~ /\Abackup-/) {
        *CORE::GLOBAL::link = sub ($$) {
            my ($path, $backup) = @_;
            return CORE::link($path, $backup) if $path ne $name || $count{backup}++;
            plant_file($backup) if $mode eq 'backup-occupied';
            if ($mode eq 'backup-unavailable') {
                $! = Errno::EPERM();
                return 0;
            }
            my $linked = CORE::link($path, $backup);
            if ($linked && $mode eq 'backup-source-replaced') {
                CORE::rename($path, "$path.moved") or die "fault: cannot move $path: $!\n";
                plant_file($path);
            }
            return $linked;
        };
    }
    # The first readlink of the folded link classifies it; the second one is
    # the recheck right before the replacement.
    *CORE::GLOBAL::readlink = sub (_) {
        my ($path) = @_;
        if ($mode eq 'swap-before-recheck' && $path eq $name && ++$count{readlink} == 2) {
            CORE::unlink($path) or die "fault: cannot swap $path: $!\n";
            CORE::symlink($swap, $path) or die "fault: cannot swap $path: $!\n";
        }
        if ($mode eq 'entry-changed' && $count{created} && $path ne $name && !$count{changed}++) {
            CORE::unlink($path) or die "fault: cannot change $path: $!\n";
            CORE::symlink('human', $path) or die "fault: cannot change $path: $!\n";
        }
        return CORE::readlink($path);
    };
    *CORE::GLOBAL::mkdir = sub (_;$) {
        my ($path, $perm) = @_;
        if ($mode eq 'directory-before-mkdir' && $path eq $name && !$count{mkdir}++) {
            plant($path);
        }
        my $made = @_ > 1 ? CORE::mkdir($path, $perm) : CORE::mkdir($path);
        # The replacement directory exists from here on.
        $count{created}++ if $made && $path eq $name;
        if ($made && $mode eq 'file-after-mkdir' && $path eq $name && !$count{replaced}++) {
            CORE::rmdir($path) or die "fault: cannot replace $path: $!\n";
            open my $fh, '>', $path or die "fault: cannot replace $path: $!\n";
            print {$fh} "human\n";
            close $fh or die "fault: cannot replace $path: $!\n";
        }
        return $made;
    };
    *CORE::GLOBAL::symlink = sub ($$) {
        my ($text, $path) = @_;
        if (($mode eq 'entry-link-fails' || $mode eq 'directory-before-restore')
            && $path ne $name && !$count{entry}++) {
            $! = Errno::EIO();
            return 0;
        }
        if ($mode eq 'directory-before-restore' && $path eq $name && !$count{restore}++) {
            plant($path);
        }
        return CORE::symlink($text, $path);
    };
    # Installed only for their own modes, so no other opendir or chmod call of
    # the program goes through them.
    if ($mode eq 'swap-before-open') {
        *CORE::GLOBAL::opendir = sub (*$) {
            my $path = $_[1];
            if ($path eq $name && $count{created} && !$count{swapped}++) {
                CORE::rename($path, "$path.moved") or die "fault: cannot move $path: $!\n";
                plant($path);
            }
            return CORE::opendir($_[0], $path);
        };
    }
    if ($mode eq 'moved-before-return') {
        # The replacement's chmod runs inside it, so its parent is "..".
        *CORE::GLOBAL::chmod = sub (@) {
            my ($perm, @paths) = @_;
            my $done = CORE::chmod($perm, @paths);
            if ($count{created} && "@paths" eq '.' && !$count{moved}++) {
                CORE::rename("../$name", "../$name.moved") or die "fault: cannot move ../$name: $!\n";
                plant("../$name");
            }
            return $done;
        };
    }
}

1;
