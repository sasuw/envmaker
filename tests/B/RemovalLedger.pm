package B::RemovalLedger;

use strict;
use warnings;
use B qw(OPf_KIDS);
use JSON::PP qw(encode_json);

my %builtin = map { $_ => 1 } qw(unlink rmdir rename);
my $rv2cv = B::opnumber('rv2cv');

sub named_sub {
    my ($cv) = @_;
    my $name = $cv->NAME_HEK;
    return $name if defined $name;
    my $gv = $cv->GV;
    return unless $gv->isa('B::GV');
    $name = $gv->NAME;
    return $name unless $name =~ /\A(?:__ANON__|BEGIN|UNITCHECK|CHECK|INIT|END)\z/;
    return;
}

sub named_owner {
    my ($cv) = @_;
    while ($cv->isa('B::CV')) {
        my $name = named_sub($cv);
        return $name if defined $name;
        $cv = $cv->OUTSIDE;
    }
    return 'top level';
}

sub stash_cvs {
    my ($stash, $prefix, $seen, $visit) = @_;
    return if $seen->{$stash}++;
    no strict 'refs';
    for my $symbol (sort keys %$stash) {
        my $qualified = $prefix . $symbol;
        if ($symbol =~ /::\z/) {
            my $child = *{$qualified}{HASH};
            stash_cvs($child, $qualified, $seen, $visit) if $child;
        } elsif (my $code = *{$qualified}{CODE}) {
            $visit->(B::svref_2object($code));
        }
    }
}

sub direct_call {
    my ($op, $pad) = @_;
    # The callee is the last child of the call's argument list. Ignore GVs
    # elsewhere in the arguments, method names and calls through references.
    my $args = $op->first;
    return unless $args->flags & OPf_KIDS;
    my $callee = $args->first;
    $callee = $callee->sibling while ${$callee->sibling};
    return unless $callee->name eq 'rv2cv'
        || ($callee->name eq 'null' && $callee->targ == $rv2cv);
    my $glob = $callee->first;
    return unless $glob->name eq 'gv';
    my $gv = $glob->isa('B::PADOP') ? $pad->[$glob->padix] : $glob->gv;
    return unless $gv && $gv->isa('B::GV');

    my $package = $gv->STASH->NAME;
    my $name = $gv->NAME;
    return $name if $package eq 'CORE' && $builtin{$name};
    return 'remove_tree' if $package eq 'File::Path' && $name eq 'remove_tree';

    # An imported call uses the caller's glob, but the CV retains its
    # original glob. Merely sharing its unqualified name is insufficient.
    my $cv = $gv->CV;
    return unless $cv->isa('B::CV');
    my $original = $cv->GV;
    return 'remove_tree' if $original->isa('B::GV')
        && $original->STASH->NAME eq 'File::Path' && $original->NAME eq 'remove_tree';
    return;
}

sub scan_ops {
    my ($op, $file, $origin, $pad, $seen, $counts) = @_;
    return unless $$op && !$seen->{$$op}++;
    my $name = $op->name;
    if ($origin eq $file) {
        my $operation = $builtin{$name} ? $name
            : $name eq 'entersub' ? direct_call($op, $pad) : undef;
        $counts->{$operation}++ if defined $operation;
    }

    if ($op->flags & OPf_KIDS) {
        for (my $child = $op->first; $$child; $child = $child->sibling) {
            # Include nulled COPs and keep each nested scope's file local.
            $origin = $child->file if $child->isa('B::COP');
            scan_ops($child, $file, $origin, $pad, $seen, $counts);
        }
    }

    if ($op->isa('B::PMOP')) {
        # Perl can store regex code and executable substitution replacements
        # outside the ordinary child list.
        for my $extra ($op->code_list, $op->pmreplroot) {
            next unless ref($extra) && $extra->isa('B::OP');
            scan_ops($extra, $file, $origin, $pad, $seen, $counts);
        }
    }
}

sub scan_cv {
    my ($cv, $root, $file, $owner, $seen, $counts) = @_;
    return unless $$root;
    # Clones can share the same tree. Count its call sites only once.
    return if $seen->{$$root}++;

    my $padlist = $cv->PADLIST;
    my ($names, $values) = $padlist->isa('B::PADLIST') ? $padlist->ARRAY : ();
    my @pad = $values ? $values->ARRAY : ();
    scan_ops($root, $file, $file, \@pad, {}, $counts->{$owner} //= {});
    # A my sub can have an empty CV slot and keep its body in the pad name.
    my @prototypes = $names ? map { $_->PROTOCV }
        grep { $_->isa('B::PADNAME') } $names->ARRAY : ();
    for my $nested (@pad, @prototypes) {
        next unless $nested->isa('B::CV') && ($nested->FILE // '') eq $file;
        scan_cv($nested, $nested->ROOT, $file, named_sub($nested) // $owner, $seen, $counts);
    }
}

sub compile {
    return sub {
        my (%counts, %seen);
        my $file = $0;
        my $program = B::main_root();
        # A BEGIN block can exit successfully before Perl finishes parsing.
        return unless $$program;
        scan_cv(B::main_cv(), $program, $file, 'top level', \%seen, \%counts);
        my $visit = sub {
            my ($cv) = @_;
            return unless $cv->isa('B::CV') && ($cv->FILE // '') eq $file;
            scan_cv($cv, $cv->ROOT, $file, named_owner($cv), \%seen, \%counts);
        };
        stash_cvs(\%main::, 'main::', {}, $visit);
        for my $blocks (B::begin_av(), B::unitcheck_av(), B::check_av(), B::init_av(), B::end_av()) {
            next unless $blocks->isa('B::AV');
            $visit->($_) for $blocks->ARRAY;
        }
        print encode_json(['removal-ledger-v1', \%counts]), "\n"
            or die "$file: cannot write removal scan: $!";
    };
}

1;
