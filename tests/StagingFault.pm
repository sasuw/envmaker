package StagingFault;
use strict;
use warnings;
use Errno ();
use File::Basename qw(dirname);
use IO::Handle ();

# Loaded only in disposable writer subprocesses. Limit the synthetic fault
# to this invocation's staging descriptor or publication destination.
BEGIN {
    *CORE::GLOBAL::rename = sub ($$) {
        my ($from, $to) = @_;
        if ($to eq $ENV{STAGING_DESTINATION}) {
            if ($ENV{STAGING_FAULT} eq 'replace-stage') {
                -f $from or die "Missing staged file at pre-rename replacement boundary\n";
                CORE::rename($ENV{STAGING_REPLACEMENT}, $from)
                    or die "Cannot replace staged file in fixture: $!";
            }
            if ($ENV{STAGING_FAULT} eq 'replace-stage' || ($ENV{STAGING_FAULT} eq 'rename' && -f $to)) {
                $! = Errno::EIO();
                return 0;
            }
            if ($ENV{STAGING_FAULT} eq 'rename' && !-d $to) {
                mkdir $to or die "Cannot set up rename obstruction: $!";
            }
            if (my ($signal) = $ENV{STAGING_FAULT} =~ /\A(HUP|INT|TERM|handler|ignore|exit)\z/) {
                -f $from or die "Missing staged file at pre-rename signal boundary\n";
                print STDERR "Signal at staged rename\n";
                $signal = 'TERM' if $signal =~ /\A(?:handler|ignore|exit)\z/;
                kill $signal, $$ or die "Cannot deliver fixture signal: $!";
            }
        }
        return CORE::rename($from, $to);
    };
}

INIT {
    my $fault = $ENV{STAGING_FAULT};
    if ($fault =~ /\A(?:write|sync|child-status)\z/) {
        no warnings 'redefine';
        # File::Temp::new on the baseline writer calls its own tempfile.
        for my $package (qw(Envmaker::OverlayState Envmaker::TargetGuard File::Temp main)) {
            my $allocate = $package->can('tempfile') or next;
            no strict 'refs';
            *{"${package}::tempfile"} = sub {
                my ($fh, $file) = $allocate->(@_);
                return ($fh, $file) unless dirname($file) eq dirname($ENV{STAGING_DESTINATION});
                if ($fault eq 'write') {
                    tie *$fh, 'StagingFault::WriteHandle', $fh;
                } else {
                    bless $fh, 'StagingFault::SyncHandle';
                }
                return ($fh, $file);
            };
        }
    }
}

{
    package StagingFault::WriteHandle;
    use Scalar::Util qw(weaken);
    sub TIEHANDLE {
        my ($class, $fh) = @_;
        my $self = bless { handle => $fh }, $class;
        weaken($self->{handle});
        return $self;
    }
    sub UNTIE {}
    sub BINMODE { return 1; }
    sub PRINT {
        my ($self) = @_;
        # Leave the real descriptor available to the baseline destructor.
        untie *{$self->{handle}};
        $! = Errno::EIO();
        return undef;
    }
}

{
    package StagingFault::SyncHandle;
    our @ISA = ('IO::Handle');
    sub sync {
        if ($ENV{STAGING_FAULT} eq 'child-status') {
            $? = 19 << 8;
            $! = 0;
        } else {
            $! = Errno::EIO();
        }
        return undef;
    }
}

1;
