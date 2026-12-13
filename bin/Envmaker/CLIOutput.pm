package Envmaker::CLIOutput;
use strict;
use warnings;
use Encode qw(decode FB_CROAK);
use JSON::PP ();
use Exporter 'import';
our @EXPORT_OK = qw(emit);

sub boolean { return $_[0] ? JSON::PP::true : JSON::PP::false; }
sub json { return JSON::PP->new->canonical->utf8; }

# The shell passes path bytes in records on stdin. Use byte values as code
# points for paths that do not decode as UTF-8.
sub path_text {
    my $bytes = shift;
    my $copy = $bytes;
    my $text = eval { decode('UTF-8', $copy, FB_CROAK) };
    return defined $text ? $text : decode('ISO-8859-1', $bytes);
}

sub shell_result {
    my ($command, $dry_run) = @ARGV;
    local $/ = "\0";
    my @fields;
    while (defined(my $field = <STDIN>)) {
        chomp $field;
        push @fields, $field;
    }
    my $result = { command => $command, dry_run => boolean($dry_run) };
    if ($command eq 'init') {
        $result->{path} = path_text($fields[0]);
    } elsif ($command eq 'listdirs') {
        $result->{mode} = shift @fields;
        my @directories;
        while (@fields) {
            my ($source, $path, $exists) = splice @fields, 0, 3;
            push @directories, { source_id => length($source) ? $source : undef,
                path => path_text($path), exists => boolean($exists) };
        }
        $result->{directories} = \@directories;
    } elsif ($command eq 'ls' || $command eq 'del') {
        $result->{paths} = [map { path_text($_) } @fields];
        $result->{count} = scalar @fields;
        $result->{removed_count} = $dry_run ? 0 : scalar @fields if $command eq 'del';
    } elsif ($command eq 'execstow') {
        my ($action, $dirs, $packages, $files, $changed) = @fields;
        $result->{action} = $action;
        @$result{qw(directory_count package_count file_count)} = map { 0 + $_ } ($dirs, $packages, $files);
        $result->{changed_count} = $dry_run ? undef : 0 + $changed;
    } elsif ($command eq 'migrate-names') {
        my ($noop, $migrated, $reapply) = @fields;
        @$result{qw(noop migrated reapply)} = map { boolean($_) } ($noop, $migrated, $reapply);
    } else {
        die "Unknown shell result: $command\n";
    }
    print json()->encode($result), "\n";
}

# Quote control characters without obscuring ordinary Unicode paths.
sub label { return JSON::PP->new->allow_nonref->encode($_[0]); }

sub owner {
    my ($owner) = @_;
    return "$owner->{source_id} " . label($owner->{source_entry});
}

sub selection {
    my ($entry) = @_;
    print label($entry->{target}), " <- ", owner($entry->{owner}), "\n";
    print "  Shadowed: ", owner($_), "\n" for @{$entry->{shadowed}};
}

sub plan {
    my ($plan) = @_;
    print "No targets selected.\n" unless @{$plan->{targets}};
    selection($_) for @{$plan->{targets}};
}

sub listing {
    my ($targets, $recorded) = @_;
    for my $entry (@$targets) {
        print label($entry->{target}), " <- ", owner($entry->{owner});
        print $entry->{owned} ? ' (owned)' : ' (ownership changed)' if $recorded;
        print "\n";
    }
}

sub emit {
    my ($action, $result, $preview) = @_;
    if (($ENV{DFT_CLI_OUTPUT} // 'json') eq 'json') {
        print json()->encode($result), "\n";
        return;
    }
    binmode STDOUT, ':encoding(UTF-8)';
    my $kind = $result->{kind} // '';
    my $generation = $result->{generation} // 'none';
    if ($action eq 'plan') {
        print "Overlay winners for ", label($result->{target_root}), "\n";
        plan($result);
    } elsif ($action eq 'explain') {
        if ($result->{selected}) {
            selection($result);
        } else {
            print "No owner selected for ", label($result->{target}), ".\n";
        }
    } elsif ($action eq 'ls') {
        print "Applied overlay generation: $generation\n";
        print "An operation is pending. Run recover inspect for details.\n" if $result->{pending};
        print "No recorded overlay links.\n" unless @{$result->{targets}};
        listing($result->{targets}, 1);
    } elsif ($kind eq 'overlay-delete-preview') {
        print "Deletion preview for overlay generation $generation.\n";
        print "Stow simulation has not run.\n";
        print "No recorded overlay links to remove.\n" unless @{$result->{targets}};
        listing($result->{targets}, 0);
    } elsif ($kind eq 'overlay-preview' || $kind eq 'overlay-migration-preview') {
        if ($kind eq 'overlay-migration-preview') {
            my $migration = $result->{migration};
            print "Migration preview from $migration->{from}.\n";
            my $links = $migration->{links};
            print "No legacy links to replace.\n" unless keys %$links;
            for my $target (sort keys %$links) {
                print "Would replace ", label($target), " -> ", label($links->{$target}{text}),
                    ($links->{$target}{folded} ? " (folded directory)" : ""), "\n";
            }
        } else {
            print "Overlay apply preview.\n";
        }
        print "Stow simulation has not run.\n";
        plan($result->{plan});
    } elsif ($action eq 'inspect') {
        print "Pending operation $result->{id}\n";
        print "Target: ", label($result->{target_root}), "\n";
        print "Phase: $result->{phase}\n";
        print "Last completed checkpoint: ", ($result->{last_completed} // 'none'), "\n";
        print "Generations: ", ($result->{old}{generation} // 'none'), " -> ",
            ($result->{new}{generation} // 'none'), "\n";
    } elsif ($action eq 'rebind-device') {
        my $verb = $preview ? 'Would rebind' : 'Rebound';
        print "$verb $result->{rebound} recorded path(s) in generation $generation.\n";
    } elsif ($action eq 'resume' || $action eq 'restore') {
        my $verb = $action eq 'resume' ? 'Resumed' : 'Restored';
        print "$verb the pending operation. Applied overlay generation: $generation.\n";
        print "Restored the original legacy links.\n" if $result->{legacy_restored};
    } elsif ($result->{noop}) {
        print $result->{generation} ? "Overlay generation $generation is already up to date.\n"
            : "No recorded overlay links. No changes were needed.\n";
    } else {
        my $outcome = $action eq 'delete' ? 'Removed the recorded overlay links'
            : $action eq 'migrate' ? "Migrated links to overlay generation $generation"
            : $result->{generation} ? "Applied overlay generation $generation" : 'Removed the previous overlay links';
        print "$outcome (operation $result->{operation}).\n";
    }
}

1;
