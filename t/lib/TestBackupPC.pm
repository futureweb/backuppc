#
# TestBackupPC: run the programs of this source tree in a temporary directory
#
# DESCRIPTION
#
#   Installs a copy of bin and lib in a temporary directory, with its own configuration,
#   data and server.  Nothing outside of this directory is used or changed, so the tests
#   can run as any user, also on a machine with a BackupPC installation:
#
#       prove t/
#
#   BackupPC::XS, rsync_bpc and rsync are required; the tests are skipped if one of them
#   is missing.  A different rsync_bpc can be used with
#
#       RSYNC_BPC=/path/to/rsync_bpc prove t/
#
#   The client is a local directory, which is transferred with rsync without ssh.
#
#   With TEST_KEEP=1 the temporary directory is kept.
#

package TestBackupPC;

use strict;
use warnings;

use Cwd            qw(abs_path);
use File::Basename qw(dirname);
use File::Copy     qw(copy);
use File::Find     qw(find);
use File::Path     qw(mkpath rmtree);
use File::Temp     qw(tempdir);
use Test::More;

my $Source = abs_path(dirname(__FILE__) . "/../..");

#
# Returns the reason why the tests can't run, or undef
#
sub missing
{
    return "BackupPC::XS is not installed" if ( !eval { require BackupPC::XS; 1 } );
    return "rsync_bpc is not installed"    if ( !rsyncBpc() );
    return "rsync is not installed"        if ( !which("rsync") );
    return;
}

sub which
{
    my($name) = @_;
    foreach my $dir ( split(/:/, $ENV{PATH}), "/usr/local/bin", "/usr/bin" ) {
        return "$dir/$name" if ( -x "$dir/$name" && -f _ );
    }
    return;
}

sub rsyncBpc
{
    return $ENV{RSYNC_BPC} || which("rsync_bpc");
}

sub new
{
    my($class) = @_;

    my $dir  = tempdir("backuppc-test-XXXXXX", TMPDIR => 1, CLEANUP => 0);
    my $self = bless({dir => $dir, pid => $$, clock => time - 30 * 86400}, $class);

    mkpath([map {"$dir/$_"} qw(conf/pc data/pc data/pool data/cpool log run client install)]);
    foreach my $part ( qw(bin lib) ) {
        find({no_chdir => 1, wanted => sub { $self->install($_) }}, "$Source/$part");
    }

    #
    # Replacement for ssh: skip the options and the host, and run the command here
    #
    $self->write("$dir/install/localsh", <<'EOF', 0755);
#!/bin/sh
while [ $# -gt 0 ]; do
    case "$1" in
        -l) shift 2 ;;
        -*) shift ;;
        *) break ;;
    esac
done
shift
exec "$@"
EOF
    my $user = getpwuid($>);
    $self->write("$dir/conf/hosts", "host\tdhcp\tuser\tmoreUsers\nh1\t0\t$user\t\n");
    $self->config();
    $self->startServer();
    return $self;
}

#
# Copy a file, and fill in the directories as makeDist and configure.pl do
#
sub install
{
    my($self, $path) = @_;
    return if ( !-f $path );

    (my $dest = $path) =~ s{^\Q$Source\E}{$self->{dir}/install};
    mkpath(dirname($dest));
    my $text = $self->read($path);
    $text =~ s{/usr/local/BackupPC}{$self->{dir}/install}g;
    $text =~ s{^(my \$Busy(Retry|Wait) *= )\d+}{${1}1}mg;     # don't wait long for other programs
    $text =~ s{__INSTALLDIR__}{$self->{dir}/install}g;
    $text =~ s{__TOPDIR__}{$self->{dir}/data}g;
    $text =~ s{__CONFDIR__}{$self->{dir}/conf}g;
    $self->write($dest, $text, (stat($path))[2] & 0777);
}

#
# Write the configuration, with optional changes as Perl code
#
sub config
{
    my($self, $extra) = @_;
    my $dir  = $self->{dir};
    my $text = $self->read("$Source/conf/config.pl");

    $text .= <<EOF . ($extra || "");
\$Conf{TopDir}             = '$dir/data';
\$Conf{ConfDir}            = '$dir/conf';
\$Conf{LogDir}             = '$dir/log';
\$Conf{RunDir}             = '$dir/run';
\$Conf{InstallDir}         = '$dir/install';
\$Conf{MyPath}             = '$ENV{PATH}';
\$Conf{ServerHost}         = 'localhost';
\$Conf{BackupPCUser}       = '@{[scalar(getpwuid($>))]}';
\$Conf{BackupPCUserVerify} = 0;
\$Conf{WakeupSchedule}     = [0];
\$Conf{BlackoutPeriods}    = [];
\$Conf{DfCmd}              = '';
\$Conf{DfInodeUsageCmd}    = '';
\$Conf{PingCmd}            = '&{sub {0}}';
\$Conf{XferMethod}         = 'rsync';
\$Conf{ClientNameAlias}    = 'localhost';
\$Conf{RsyncShareName}     = ['$dir/client'];
\$Conf{RsyncSshArgs}       = ['-e', '$dir/install/localsh'];
\$Conf{RsyncClientPath}    = '@{[which("rsync")]}';
\$Conf{RsyncBackupPCPath}  = '@{[rsyncBpc()]}';
\$Conf{FullKeepCnt}        = 1000;
\$Conf{IncrKeepCnt}        = 1000;
\$Conf{EMailAdminUserName} = '';
EOF
    #
    # the last value counts, but each one must be complete
    #
    $self->write("$dir/conf/config.pl", "$text\n1;\n");
}

sub read
{
    my($self, $path) = @_;
    open(my $fh, "<:raw", $path) or die("Can't read $path: $!\n");
    local $/;
    my $text = <$fh>;
    close($fh);
    return defined($text) ? $text : "";
}

sub write
{
    my($self, $path, $text, $mode) = @_;
    open(my $fh, ">:raw", $path) or die("Can't write $path: $!\n");
    print($fh $text);
    close($fh) or die("Can't write $path: $!\n");
    chmod($mode, $path) if ( $mode );
}

#
# Change a file of the client.  Each change gets a different time, so that rsync notices it.
#
sub client
{
    my($self, %files) = @_;
    foreach my $name ( keys(%files) ) {
        my $path = "$self->{dir}/client/$name";
        mkpath(dirname($path));
        $self->write($path, $files{$name});
        $self->{clock} += 10;
        utime($self->{clock}, $self->{clock}, $path);
    }
}

#
# Run a program, and return its output.  The exit status is in $?.
#
sub run
{
    my($self, $prog, @args) = @_;
    return $self->pipe(sub { exec("$self->{dir}/install/bin/$prog", @args) });
}

#
# The same with a full disk: each write to a file fails.  Empty files can be created.
#
sub runDiskFull
{
    my($self, $prog, @args) = @_;
    return $self->pipe(sub {
        $SIG{XFSZ} = "IGNORE";
        exec("/bin/sh", "-c", 'ulimit -f 0; exec "$@"', "sh", "$self->{dir}/install/bin/$prog", @args);
    });
}

sub pipe
{
    my($self, $child) = @_;
    defined(my $pid = open(my $fh, "-|")) or die("Can't fork: $!\n");
    if ( !$pid ) {
        open(STDERR, ">&STDOUT");
        $child->();
        exit(127);
    }
    local $/;
    my $out = <$fh>;
    close($fh);
    $self->{output} = defined($out) ? $out : "";
    return $self->{output};
}

#
# Run a program, and kill it after a number of steps.  A step is each change of a file or a
# directory that the Perl code makes itself or with BackupPC::XS.  Returns false if the program
# finished before.
#
sub runKilled
{
    my($self, $steps, $prog, @args) = @_;
    $self->runSteps("kill", $steps, $prog, @args);
    return ($? & 127) == 9;
}

#
# The same, but after this number of steps the disk is full, so that nothing can be written to
# files.  Returns false if the program finished before.
#
sub runFullAfter
{
    my($self, $steps, $prog, @args) = @_;
    $self->runSteps("full", $steps, $prog, @args);
    return $self->{output} =~ /^test: disk full$/m;
}

#
# The same, but after this number of steps the program gets two signals, as from the server if a
# backup is stopped
#
sub runStopped
{
    my($self, $steps, $prog, @args) = @_;
    $self->runSteps("stop", $steps, $prog, @args);
    return $self->{output} =~ /^test: stopped$/m;
}

sub runSteps
{
    my($self, $what, $steps, $prog, @args) = @_;
    my @cmd = $self->stepsCommand($what, $steps, "$self->{dir}/install/bin/$prog");
    $self->pipe(sub {
        $SIG{XFSZ} = "IGNORE";
        exec(@cmd, @args);
    });
}

#
# The command that runs a program this way
#
sub stepsCommand
{
    my($self, $what, $steps, $path) = @_;
    my $file = "$self->{dir}/install/steps.pl";

    $self->write($file, <<'EOF') if ( !-f $file );
my($what, $steps, $pid);
sub step
{
    return           if ( $$ != $pid || --$steps > 0 );
    kill("KILL", $$) if ( $what eq "kill" );
    if ( $what eq "stop" ) {
        print("test: stopped\n") if ( $steps == 0 );
        kill("INT",  $$) if ( $steps == 0 );
        kill("TERM", $$) if ( $steps == -1 );
        return;
    }
    return if ( $steps < 0 );
    print("test: disk full\n");
    system("prlimit", "--pid", $$, "--fsize=0:0") == 0 || die("can't run prlimit\n");
}
BEGIN {
    ($what, $steps) = splice(@ARGV, 0, 2);
    $pid = $$;
    $|   = 1;
    no warnings;
    *CORE::GLOBAL::rename = sub ($$) { my $ret = CORE::rename($_[0], $_[1]); my $err = $!; step(); $! = $err; $ret };
    *CORE::GLOBAL::unlink = sub (@) { my $ret = CORE::unlink(@_); my $err = $!; step(); $! = $err; $ret };
    *CORE::GLOBAL::rmdir = sub (;$) { my $ret = CORE::rmdir(@_ ? $_[0] : $_); my $err = $!; step(); $! = $err; $ret };
    *CORE::GLOBAL::mkdir = sub (;$$) {
        my $ret = @_ > 1 ? CORE::mkdir($_[0], $_[1]) : CORE::mkdir($_[0]);
        my $err = $!;
        step();
        $! = $err;
        $ret;
    };
}
use BackupPC::XS;
BEGIN {
    no strict "refs";
    no warnings;
    foreach my $name ( qw(Attrib::write AttribCache::flush DeltaRefCnt::flush PoolRefCnt::write) ) {
        my $orig = \&{"BackupPC::XS::$name"};
        *{"BackupPC::XS::$name"} =
          sub { my @ret = wantarray ? $orig->(@_) : scalar($orig->(@_)); step(); wantarray ? @ret : $ret[0] };
    }
}
$0 = shift(@ARGV);
do($0);
die($@) if ( $@ );
EOF
    return ($^X, "-I$self->{dir}/install/lib", $file, $what, $steps, $path);
}

#
# Save and restore everything below the data directory
#
sub save
{
    my($self) = @_;
    rmtree("$self->{dir}/saved");
    $self->pipe(sub { exec("cp", "-a", "$self->{dir}/data", "$self->{dir}/saved") });
    $self->{savedExpected} = {%{$self->{expected}}};
}

sub reset
{
    my($self) = @_;
    rmtree("$self->{dir}/data");
    $self->pipe(sub { exec("cp", "-a", "$self->{dir}/saved", "$self->{dir}/data") });
    $self->{expected} = {%{$self->{savedExpected}}};
}

#
# Make a backup, and remember what the client contains.  Returns the number of the backup,
# or undef if it failed.
#
sub dump
{
    my($self, $type) = @_;
    my $files = $self->tree("$self->{dir}/client");

    $self->run("BackupPC_dump", "-m", $type, "h1");
    return if ( $self->{output} !~ /backup complete/ );
    my @nums = $self->nums();
    $self->{expected}{$nums[-1]} = $files;
    return $nums[-1];
}

#
# The numbers in the list of backups
#
sub nums
{
    my($self) = @_;
    my $path = "$self->{dir}/data/pc/h1/backups";
    return if ( !-f $path );
    return map { (split(/\t/, $_))[0] } split(/\n/, $self->read($path));
}

#
# Contents of a directory: relative path => contents
#
sub tree
{
    my($self, $root) = @_;
    my %files;
    find(
        {
            no_chdir => 1,
            wanted   => sub {
                return if ( $_ eq $root );
                (my $name = $_) =~ s{^\Q$root\E/}{};
                $files{$name} = -l $_ ? "-> " . readlink($_) : -d $_ ? "(directory)" : $self->read($_);
            }
        },
        $root
    );
    return \%files;
}

#
# Restore a backup with BackupPC_tarCreate
#
sub restore
{
    my($self, $num) = @_;
    my $dir = "$self->{dir}/restore";
    rmtree($dir);
    mkpath($dir);
    $self->pipe(sub {
        exec(
            "/bin/sh", "-c", '"$1" -m -h h1 -n "$2" -s "$3" / 2>/dev/null | (cd "$4" && tar -xf - 2>/dev/null)',
            "sh",      "$self->{dir}/install/bin/BackupPC_tarCreate",
            $num,      "$self->{dir}/client", $dir
        );
    });
    return $self->tree($dir);
}

#
# Compare backups with what the client had at that time.  Returns a list of differences.
#
sub wrong
{
    my($self, @nums) = @_;
    my @wrong;

    foreach my $num ( @nums ) {
        my $expected = $self->{expected}{$num};
        if ( !$expected ) {
            push(@wrong, "backup $num is unexpected");
            next;
        }
        my $got = $self->restore($num);
        my %all = (%$expected, %$got);
        my @bad = grep { !defined($got->{$_}) || !defined($expected->{$_}) || $got->{$_} ne $expected->{$_} }
          sort(keys(%all));
        push(@wrong, "backup $num: " . @bad . " of " . keys(%all) . " files are wrong, for example $bad[0]")
          if ( @bad );
    }
    return @wrong;
}

#
# Test: each backup in the list (or each of the given ones) is complete
#
sub backupsOk
{
    my($self, $name, @nums) = @_;
    @nums = $self->nums() if ( !@nums );
    my @wrong = @nums ? $self->wrong(@nums) : ("there are no backups");

    local $Test::Builder::Level = $Test::Builder::Level + 1;
    my $ok = ok(!@wrong, $name);
    diag($_) foreach ( @wrong );
    return $ok;
}

#
# Run the nightly clean-up several times.  The pool files are made older before, since files
# that are newer than a week are never removed.
#
sub nightly
{
    my($self, $count) = @_;
    for ( 1 .. $count || 1 ) {
        my $old = time - 30 * 86400;
        utime($old, $old, $self->poolFiles());
        $self->run("BackupPC_refCountUpdate", "-m", "-s", "-c", "-P", 0, "-r", "0-255");
    }
    return $self->{output};
}

sub poolFiles
{
    my($self) = @_;
    my @files;
    find({no_chdir => 1, wanted => sub { push(@files, $_) if ( -f $_ && m{/[\da-f]{32,}$} ) }},
        "$self->{dir}/data/cpool", "$self->{dir}/data/pool");
    return @files;
}

sub startServer
{
    my($self) = @_;
    my @files = map {"$self->{dir}/run/BackupPC.$_"} qw(sock pid);
    unlink(@files);
    $self->run("BackupPC", "-d");
    for ( my $i = 0 ; $i < 100 && !(-S $files[0] && -s $files[1]) ; $i++ ) {
        select(undef, undef, undef, 0.1);
    }
}

sub stopServer
{
    my($self) = @_;
    my $pidFile = "$self->{dir}/run/BackupPC.pid";
    return if ( !-f $pidFile );
    my $pid = $self->read($pidFile) + 0;
    return if ( $pid <= 1 );
    for ( my $i = 0 ; $i < 600 && kill(0, $pid) ; $i++ ) {
        #
        # the server only looks at a signal after the next event if it comes at the wrong moment
        #
        kill("INT", $pid) if ( $i % 20 == 0 );
        select(undef, undef, undef, 0.1);
    }
}

sub DESTROY
{
    my($self) = @_;
    return if ( $self->{pid} != $$ );
    local $?;
    $self->stopServer();
    if ( $ENV{TEST_KEEP} ) {
        diag("$self->{dir} is kept");
    } else {
        rmtree($self->{dir});
    }
}

1;
