#!/usr/bin/perl

# Backups with ftp, from a small server that is part of this test

use strict;
use warnings;

use FindBin;
use IO::Socket::INET;
use POSIX qw(strftime);
use Test::More;
use lib "$FindBin::Bin/lib";
use TestBackupPC;

plan(skip_all => TestBackupPC::missing())               if ( TestBackupPC::missing() );
plan(skip_all => "Net::FTP is not installed") if ( !eval { require Net::FTP; 1 } );

#
# The server: one connection after the other.  If the file $dir/truncate exists, the contents of the file with this
# name aren't sent.
#
sub server
{
    my($dir) = @_;
    my $socket = IO::Socket::INET->new(Listen => 5, LocalAddr => "127.0.0.1", Proto => "tcp") or die("Can't listen: $!\n");
    my $pid = fork();
    return ($pid, $socket->sockport()) if ( $pid );
    open(STDOUT, ">", "/dev/null");
    open(STDERR, ">", "/dev/null");
    alarm(600);
    while ( my $client = $socket->accept() ) {
        my($data, $cwd) = (undef, "");
        print($client "220 test\r\n");
        while ( my $line = <$client> ) {
            $line =~ s/[\r\n]+$//;
            my($cmd, $arg) = split(/ /, $line, 2);
            if ( uc($cmd) eq "USER" ) {
                print($client "331 password\r\n");
            } elsif ( uc($cmd) =~ /^(PASS|TYPE|CWD|NOOP)$/ ) {
                $cwd = $arg if ( uc($cmd) eq "CWD" );
                print($client (uc($cmd) eq "PASS" ? "230" : uc($cmd) eq "CWD" ? "250" : "200"), " ok\r\n");
            } elsif ( uc($cmd) eq "PASV" ) {
                $data = IO::Socket::INET->new(Listen => 1, LocalAddr => "127.0.0.1", Proto => "tcp");
                print($client "227 ok (127,0,0,1," . int($data->sockport() / 256) . "," . $data->sockport() % 256 . ")\r\n");
            } elsif ( uc($cmd) =~ /^(LIST|RETR)$/ && $data ) {
                my $path = defined($arg) && $arg ne "" ? "$cwd/$arg" : $cwd;
                my $text = "";
                if ( $path =~ /secret/ ) {
                    print($client "550 permission denied\r\n");
                    next;
                }
                if ( uc($cmd) eq "RETR" ) {
                    my $name = -f "$dir/truncate" ? slurp("$dir/truncate") : "";
                    $text = slurp($path) if ( $path !~ m{/\Q$name\E$} || $name eq "" );
                } else {
                    opendir(my $fh, $path);
                    foreach my $name ( sort(grep { !/^\.\.?$/ } readdir($fh)) ) {
                        my @s = lstat("$path/$name");
                        my $link = readlink("$path/$name");
                        $s[7] = 1000 if ( $name =~ /broken|growing/ );
                        $text .= sprintf(
                            "%s 1 0 0 %d %s %s%s\r\n",
                            defined($link) ? "lrwxrwxrwx" : -d _ ? "drwxr-xr-x" : "-rw-r--r--",
                            $s[7], strftime("%b %d %Y", localtime($s[9])), $name, defined($link) ? " -> $link" : ""
                        );
                    }
                }
                print($client "150 ok\r\n");
                my $conn = $data->accept();
                binmode($conn);
                my $cut = $path =~ /broken/ && length($text) > 20000;
                print($conn $cut ? substr($text, 0, 20000) : $text);
                close($conn);
                $data = undef;
                print($client $cut ? "426 aborted\r\n" : "226 done\r\n");
            } elsif ( uc($cmd) eq "FEAT" ) {
                print($client "211-Features:\r\n SIZE\r\n REST STREAM\r\n211 end\r\n");
            } elsif ( uc($cmd) eq "REST" ) {
                print($client "350 ok\r\n");
            } elsif ( uc($cmd) eq "SIZE" ) {
                print($client -f "$cwd/$arg" ? "213 " . (-s _) . "\r\n" : "550 no such file\r\n");
            } elsif ( uc($cmd) eq "MKD" ) {
                print($client mkdir($arg) ? "257 \"$arg\"\r\n" : "550 failed\r\n");
            } elsif ( uc($cmd) =~ /^(STOR|ALLO)$/ ) {
                if ( uc($cmd) eq "ALLO" ) {
                    print($client "202 ok\r\n");
                    next;
                }
                if ( $arg =~ /readonly/ || !open(my $fh, ">:raw", $arg) ) {
                    print($client "550 failed\r\n");
                } else {
                    print($client "150 ok\r\n");
                    my $conn = $data->accept();
                    local $/;
                    print($fh scalar(<$conn>) // "");
                    close($fh);
                    print($client "226 done\r\n");
                }
                $data = undef;
            } elsif ( uc($cmd) eq "QUIT" ) {
                print($client "221 bye\r\n");
                last;
            } else {
                print($client "502 unknown\r\n");
            }
        }
    }
    POSIX::_exit(0);
}

sub slurp
{
    my($path) = @_;
    open(my $fh, "<:raw", $path) or return "";
    local $/;
    return scalar(<$fh>);
}

my $t = TestBackupPC->new();
my($pid, $port) = server($t->{dir});
END { kill("TERM", $pid) if ( $pid ); }
$t->config(<<"EOF");
\$Conf{XferMethod}       = 'ftp';
\$Conf{FtpShareName}     = ['$t->{dir}/client'];
\$Conf{FtpUserName}      = 'user';
\$Conf{FtpPasswd}        = 'test';
\$Conf{FtpPort}          = $port;
\$Conf{FtpPassive}       = 1;
\$Conf{NmbLookupCmd}     = '';
\$Conf{ClientNameAlias}  = '127.0.0.1';
EOF

sub backupLog
{
    my($num) = @_;
    return $t->run("BackupPC_zcat", "$t->{dir}/data/pc/h1/XferLOG.$num.z");
}

sub check
{
    my($type, $name) = @_;
    my $num = $t->dump($type);
    ok(defined($num), $name) or diag($t->{output});
    $t->backupsOk("$name: all backups");
}

$t->client("dir/a" => "a\n", "dir/sub/b" => "b\n", "empty" => "", "top" => "top\n", "tree/x/y" => "y\n");
symlink("top", "$t->{dir}/client/link");
check("-f", "full backup");
check("-i", "incremental backup");
$t->client("dir/a" => "changed\n", "dir/new" => "", "top" => "changed top\n");
unlink("$t->{dir}/client/dir/sub/b");
check("-i", "changed files");
system("rm", "-r", "$t->{dir}/client/tree");
$t->client("tree" => "now a file\n", "empty" => "contents\n", "new/dir/file" => "new\n");
unlink("$t->{dir}/client/link");
symlink("dir/a", "$t->{dir}/client/link");
check("-i", "a directory is replaced by a file");
check("-f", "full backup");
check("-i", "incremental backup");

#
# The contents of a file are missing.  Its previous version has to stay.
#
unlink("$t->{dir}/client/new/dir/file");
rmdir("$t->{dir}/client/new/dir");
my $expected = {%{$t->tree("$t->{dir}/client")}, "new/dir" => "(directory)", "new/dir/file" => "new\n"};
$t->client("new/dir" => "a file instead of the directory\n");
$t->write("$t->{dir}/truncate", "new/dir");
$t->run("BackupPC_dump", "-m", "-i", "h1");
my($num) = reverse($t->nums());
$t->{expected}{$num} = $expected;
like(backupLog($num), qr/complete.* 1 xferErrs \(1 bad files/, "there is an error");
$t->backupsOk("failed transfer of one file");
unlink("$t->{dir}/truncate");
check("-i", "next backup");

#
# Files that become larger after the directory was listed (the server lists them with 1000 bytes)
#
$t->client("growing" => "x" x 100000, "broken" => "short\n" x 10);
check("-i", "a file grows");
$expected = $t->tree("$t->{dir}/client");
$t->client("broken" => "y" x 100000, "growing" => "z" x 200000);
$expected->{growing} = "z" x 200000;
$t->run("BackupPC_dump", "-m", "-i", "h1");
($num) = reverse($t->nums());
$t->{expected}{$num} = $expected;
like(backupLog($num), qr/complete.* 1 xferErrs \(1 bad files/, "the transfer of one file is aborted");
$t->backupsOk("its previous version stays");
unlink(map {"$t->{dir}/client/$_"} qw(growing broken));

#
# The server refuses to send a file and the contents of a directory
#
$expected = $t->tree("$t->{dir}/client");
$t->client("secret" => "x\n", "other/secret/file" => "x\n");
$t->run("BackupPC_dump", "-m", "-f", "h1");
($num) = reverse($t->nums());
$t->{expected}{$num} = {%$expected, other => "(directory)", "other/secret" => "(directory)"};
like(backupLog($num), qr/complete.* 2 xferErrs \(2 bad files/, "there are errors");
$t->backupsOk("files that can't be read");
system("rm", "-r", map {"$t->{dir}/client/$_"} qw(secret other));

#
# A directory whose name is too long for the server
#
$t->client("x" x 255 . "/file" => "x\n", "top" => "again\n");
$num = $t->dump("-i");
ok(defined($num), "backup without this directory") or diag($t->{output});
is($t->restore($num)->{top}, "again\n", "it has the other files");
system("rm", "-r", "$t->{dir}/client/" . "x" x 255);
delete($t->{expected}{$num}{$_}) foreach ( "x" x 255, "x" x 255 . "/file" );

#
# Restore to another directory.  The directories @TargetDirs exist already.
#
my @TargetDirs;

sub restore
{
    my($num, $charset, @files) = @_;
    my $dir = "$t->{dir}/target";
    system("rm", "-rf", $dir);
    mkdir($_) foreach ( $dir, map {"$dir/$_"} @TargetDirs );
    my $list = join(", ", map {"'$_'"} @files);
    $t->write("$t->{dir}/data/pc/h1/RestoreReq.1.1", <<"EOF");
%RestoreReq = (
    num => $num, hostSrc => 'h1', shareSrc => '$t->{dir}/client', pathHdrSrc => '/', hostDest => 'h1',
    shareDest => '$dir', pathHdrDest => '/', fileList => [$list], user => 'test', reqTime => 0,
);
EOF
    $t->run("BackupPC_restore", "-m", "127.0.0.1", "h1", "RestoreReq.1.1");
    return $t->tree($dir);
}

$t->client("umlaut \xc3\xa4" => "1\n", "readonly/file" => "2\n");
check("-f", "names");
($num) = reverse($t->nums());
my %all = %{$t->{expected}{$num}};
delete(@all{"link", "readonly/file"});
is_deeply(restore($num, "", "/"), \%all, "restore everything");
like($t->{output}, qr/2 files or directories couldn't be restored|2 xferErrs/, "a symlink and a file can't be restored");
is_deeply(restore($num, "", "/top", "/dir"), {map { ($_ => $all{$_}) } grep {/^(top|dir)/} keys(%all)}, "restore two entries");
unlike($t->{output}, qr/[1-9]\d* xferErrs|failed/, "no errors") or diag($t->{output});

#
# The attributes of a directory in an older backup can't be read
#
SKIP: {
    skip("root can read each file", 6) if ( $> == 0 );
    $t->client("dir/a" => "the newest contents\n", "dir/b" => "the newest contents\n");
    check("-i", "another change");
    $t->client("dir/a" => "the last contents\n", "dir/b" => "the last contents\n");
    check("-i", "and the next one");
    my($old) = reverse(grep { $_ < ($t->nums())[-1] } $t->nums());
    my($dir) = glob("$t->{dir}/data/pc/h1/$old/f*/fdir");
    my($attr) = map { s{.*_}{}; $_ } glob("$dir/attrib_*");
    my($pool) = grep { m{/\Q$attr\E$} } $t->poolFiles();
    my $mode = (stat($pool))[2] & 0777;
    @TargetDirs = ("dir");
    is(restore($old, "", "/dir/a", "/dir/b")->{"dir/b"}, "the newest contents\n", "restore two files of an older backup");
    chmod(0, $pool);
    is_deeply(restore($old, "", "/dir/a", "/dir/b"), {dir => "(directory)"}, "nothing is restored");
    like($t->{output}, qr/[1-9]\d* (files or directories couldn't be restored|xferErrs)/, "but there is an error") or diag($t->{output});
    chmod($mode, $pool);
    chmod(0,     $dir);
    is_deeply(restore($old, "", "/dir/a", "/dir/b"), {dir => "(directory)"}, "nothing is restored if the directory can't be read");
    like($t->{output}, qr/[1-9]\d* (files or directories couldn't be restored|xferErrs)/, "there is an error too") or diag($t->{output});
    chmod(0750, $dir);
}

$t->nightly(3);
$t->backupsOk("all backups after the pool was cleaned");
done_testing();
