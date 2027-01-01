#============================================================= -*-perl-*-
#
# BackupPC::DirOps package
#
# DESCRIPTION
#
#   This library defines a BackupPC::DirOps class and a variety of
#   directory utility functions used by BackupPC.
#
# AUTHOR
#   Craig Barratt
#
# COPYRIGHT
#   Copyright (C) 2001-2025  Craig Barratt
#
#   This program is free software: you can redistribute it and/or modify
#   it under the terms of the GNU General Public License as published by
#   the Free Software Foundation, either version 3 of the License, or
#   (at your option) any later version.
#
#   This program is distributed in the hope that it will be useful,
#   but WITHOUT ANY WARRANTY; without even the implied warranty of
#   MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
#   GNU General Public License for more details.
#
#   You should have received a copy of the GNU General Public License
#   along with this program.  If not, see <http://www.gnu.org/licenses/>.
#
#========================================================================
#
# For release in 2025 with
# Version 4.4.1.
#
# See http://backuppc.sourceforge.net.
#
#========================================================================

package BackupPC::DirOps;

use strict;

use Fcntl ':mode';
use Cwd;
use Encode qw/from_to encode_utf8/;
use Data::Dumper;
use File::Path;
use Time::HiRes;

# Configure Data::Dumper for consistent output with Perl 5.38+
$Data::Dumper::Useqq    = 1;
$Data::Dumper::Sortkeys = 1;
$Data::Dumper::Terse    = 0;

use BackupPC::XS qw(:all);
use BackupPC::Storage;

use vars qw( $IODirentOk $IODirentLoaded $ReadErrCnt $XSErrCnt );
use vars qw(@ISA @EXPORT @EXPORT_OK %EXPORT_TAGS);

require Exporter;
require DynaLoader;

@ISA       = qw(Exporter DynaLoader);
@EXPORT_OK = qw( BPC_DT_UNKNOWN
  BPC_DT_FIFO
  BPC_DT_CHR
  BPC_DT_DIR
  BPC_DT_BLK
  BPC_DT_REG
  BPC_DT_LNK
  BPC_DT_SOCK
);
@EXPORT      = qw( );
%EXPORT_TAGS = ('BPC_DT_ALL' => [@EXPORT, @EXPORT_OK]);

BEGIN {
    eval "use IO::Dirent qw( readdirent );";
    $IODirentLoaded = 1 if ( !$@ );
}

#
# The need to match the constants in IO::Dirent
#
#
# With an older version of BackupPC::XS, this is the highest number of directories that are handled one by one
#
my $FlushTreeMax = 1000;

use constant BPC_DT_UNKNOWN => 0;
use constant BPC_DT_FIFO    => 1;     ## named pipe (fifo)
use constant BPC_DT_CHR     => 2;     ## character special
use constant BPC_DT_DIR     => 4;     ## directory
use constant BPC_DT_BLK     => 6;     ## block special
use constant BPC_DT_REG     => 8;     ## regular
use constant BPC_DT_LNK     => 10;    ## symbolic link
use constant BPC_DT_SOCK    => 12;    ## socket

#
# Read a directory and return the entries in sorted inode order.
# This relies on the IO::Dirent module being installed.  If not,
# the inode data is empty and the default directory order is
# returned.
#
# The returned data is a list of hashes with entries {name, type, inode, nlink}.
# The returned data includes "." and "..".
#
# $need is a hash of file attributes we need: type, inode, or nlink.
# If set, these parameters are added to the returned hash.
#
# To support browsing pre-3.0.0 backups where the charset encoding
# is typically iso-8859-1, the charsetLegacy option can be set in
# $need to convert the path from utf8 and convert the names to utf8.
#
# If IO::Dirent is successful if will get type and inode for free.
# Otherwise, a stat is done on each file, which is more expensive.
#
# If the directory can't be read, the list is empty or not complete, and $ReadErrCnt is incremented.
#
sub dirRead
{
    my($bpc, $path, $need) = @_;
    my(@entries, $addInode);

    from_to($path, "utf8", $need->{charsetLegacy})
      if ( $need->{charsetLegacy} ne "" );
    my $fh;
    if ( !opendir($fh, $path) ) {
        $ReadErrCnt++;
        return [];
    }
    if ( $IODirentLoaded && !$IODirentOk ) {
        #
        # Make sure the IO::Dirent really works - some installs
        # on certain file systems (eg: XFS) don't return a valid type.
        # and some fail to return valid inode numbers.
        #
        # Also create a temporary file to make sure the inode matches.
        #
        my $tempTestFile     = ".TestFileDirent.$$";
        my $fullTempTestFile = $bpc->{TopDir} . "/$tempTestFile";
        if ( open(my $fh, ">", $fullTempTestFile) ) {
            close($fh);
        }
        if ( opendir(my $fh, $bpc->{TopDir}) ) {
            foreach my $e ( readdirent($fh) ) {
                if ( $e->{name} eq "." && $e->{type} == BPC_DT_DIR && $e->{inode} == (stat($bpc->{TopDir}))[1] ) {
                    $IODirentOk |= 0x1;
                }
                if (   $e->{name} eq $tempTestFile
                    && $e->{type} == BPC_DT_REG
                    && $e->{inode} == (stat($fullTempTestFile))[1] ) {
                    $IODirentOk |= 0x2;
                }
            }
            closedir($fh);
        }
        unlink($fullTempTestFile) if ( -f $fullTempTestFile );
        #
        # if it isn't ok then don't check again.
        #
        if ( $IODirentOk != 0x3 ) {
            $IODirentLoaded = 0;
            $IODirentOk     = 0;
        }
    }
    if ( $IODirentOk ) {
        @entries = sort({ $a->{inode} <=> $b->{inode} } readdirent($fh));
        map { $_->{type} = 0 + $_->{type} } @entries;    # make type numeric
    } else {
        $!       = 0;
        @entries = map { {name => $_} } readdir($fh);
        $ReadErrCnt++ if ( $! );
    }
    closedir($fh);
    if ( defined($need) && %$need > 0 ) {
        for ( my $i = 0 ; $i < @entries ; $i++ ) {
            next
              if ( (!$need->{inode} || defined($entries[$i]{inode}))
                && (!$need->{type}  || defined($entries[$i]{type}))
                && (!$need->{nlink} || defined($entries[$i]{nlink})) );
            my @s = stat("$path/$entries[$i]{name}");
            $ReadErrCnt++ if ( !@s );
            $entries[$i]{nlink} = $s[3] if ( $need->{nlink} );
            if ( $need->{inode} && !defined($entries[$i]{inode}) ) {
                $addInode = 1;
                $entries[$i]{inode} = $s[1];
            }
            if ( $need->{type} && !defined($entries[$i]{type}) ) {
                my $mode = S_IFMT($s[2]);
                $entries[$i]{type} = BPC_DT_FIFO if ( S_ISFIFO($mode) );
                $entries[$i]{type} = BPC_DT_CHR  if ( S_ISCHR($mode) );
                $entries[$i]{type} = BPC_DT_DIR  if ( S_ISDIR($mode) );
                $entries[$i]{type} = BPC_DT_BLK  if ( S_ISBLK($mode) );
                $entries[$i]{type} = BPC_DT_REG  if ( S_ISREG($mode) );
                $entries[$i]{type} = BPC_DT_LNK  if ( S_ISLNK($mode) );
                $entries[$i]{type} = BPC_DT_SOCK if ( S_ISSOCK($mode) );
            }
        }
    }
    #
    # Sort the entries if inodes were added (the IO::Dirent case already
    # sorted above)
    #
    @entries = sort({ $a->{inode} <=> $b->{inode} } @entries) if ( $addInode );
    #
    # for browsing pre-3.0.0 backups, map iso-8859-1 to utf8 if requested
    #
    if ( $need->{charsetLegacy} ne "" ) {
        for ( my $i = 0 ; $i < @entries ; $i++ ) {
            from_to($entries[$i]{name}, $need->{charsetLegacy}, "utf8");
        }
    }
    return \@entries;
}

#
# Same as dirRead, but only returns the names (which will be sorted in
# inode order if IO::Dirent is installed)
#
sub dirReadNames
{
    my($bpc, $path, $need) = @_;

    my $entries = BackupPC::DirOps::dirRead($bpc, $path, $need);
    return if ( !defined($entries) );
    my @names = map { $_->{name} } @$entries;
    return \@names;
}

#
# Check if a directory contains an attrib file.
# Returns the attrib file name, or undef if none present.
#
sub dirContainsAttrib
{
    my($bpc, $dir) = @_;

    my $entries = BackupPC::DirOps::dirRead($bpc, $dir);
    foreach my $e ( @$entries ) {
        return $e->{name} if ( $e->{name} =~ /^attrib/ );
    }
}

#
# Each directory of a client is a directory with its attrib file in the backup too.  Returns true if this isn't
# possible since the names are too long.  Without this check, nothing of the backup could be completed, since
# the attributes can't be written.  There has to be some space for a higher number of the backup.
#
sub nameTooLong
{
    my($bpc, $attr, $name, $isDir) = @_;

    return 0 if ( length($name) < 80 );
    #
    # BackupPC::XS uses buffers with 8192 characters, so check the name before it is used there
    #
    return 1 if ( length($name) > 6000 );
    my $dir = $name;
    $dir =~ s{(^|/)[^/]*$}{} if ( !$isDir );
    $dir = $bpc->fileNameMangle($dir);
    return 1 if ( length($attr->getFullMangledPath("")) + 1 + length($dir) > 4095 - 80 );
    return grep({ length($_) > 255 } split(m{/}, $dir)) ? 1 : 0;
}

#
# Returns 1 if there are attributes of files below this directory of a backup.  An empty attrib file (attrib_0),
# and a temporary one of an interrupted program don't count.
#
sub dirHasFiles
{
    my($bpc, $dir) = @_;

    my $names = -d $dir ? BackupPC::DirOps::dirReadNames($bpc, $dir) : undef;
    return 0 if ( !defined($names) );
    return 1 if ( grep { /^attrib(_[\da-f]{2,})?$/ } @$names );
    foreach my $name ( @$names ) {
        return 1 if ( $name =~ /^f/ && BackupPC::DirOps::dirHasFiles($bpc, "$dir/$name") );
    }
    return 0;
}

#
# Everything in a directory of a backup, given its AttribCache: a hashref with the attributes of each name.  If
# only something below a directory was changed, it can exist without an entry; then noAttrib is set.  If something
# can't be read, $ReadErrCnt is incremented.
#
sub dirAttribAll
{
    my($bpc, $attr, $name, $compress) = @_;
    xsErrorCnt();
    my $all   = $attr->getAll($name, 1) || {};
    my $path  = $attr->getFullMangledPath($name);
    my $names = -d $path ? BackupPC::DirOps::dirReadNames($bpc, $path) || [] : [];

    delete($all->{$_}) foreach ( ".", ".." );
    if ( !%$all && grep { /^attrib_[\da-f]{2,}$/ } @$names ) {
        #
        # Either everything was removed, and this isn't written yet, or the attrib file couldn't be read.  For
        # BackupPC::XS, a directory that can't be read is empty.
        #
        $attr->flush(0, $name);
        $all   = $attr->getAll($name, 1) || {};
        $names = BackupPC::DirOps::dirReadNames($bpc, $path) || [];
        delete($all->{$_}) foreach ( ".", ".." );
        $ReadErrCnt++ if ( !%$all && grep { /^attrib_[\da-f]{2,}$/ } @$names );
    }
    $ReadErrCnt++ if ( xsErrorCnt() );
    foreach my $e ( @$names ) {
        next if ( $e !~ /^f/ );
        my $nameUM = $bpc->fileNameUnmangle($e);
        next if ( $all->{$nameUM} || !-d "$path/$e" );
        $all->{$nameUM} = {type => BPC_FTYPE_DIR, compress => $compress, noAttrib => 1};
    }
    $bpc->flushXSLibMesgs();
    return $all;
}

#
# While a new backup is made, the previous one only keeps what is different there.  This function has to be called
# before the entry $name of the new backup is replaced or removed.  $a are its attributes, or undef if there is no
# such entry.  They are moved to the previous backup, unless it already has other ones, which are older.
#
# $m is a hashref with
#    AttrNew, DeltaNew    AttribCache and DeltaRefCnt of the new backup
#    AttrOld, DeltaOld    the same for the previous one; undef if it's independent of the new one
#    client, numNew, numOld, compress
#    log                  callback with the arguments level and message
#    oldDirs              empty hashref at the start, for oldDirAdd()
#
# Returns the number of errors.  Then the caller must not continue, since a new entry would hide the previous one,
# which isn't (completely) in old.
#
sub moveToOld
{
    my($bpc, $m, $name, $a) = @_;
    my($new, $old) = ($m->{AttrNew}, $m->{AttrOld});
    my $aOld    = $old ? $old->get($name) : undef;
    my $pathNew = $new->getFullMangledPath($name);

    if ( !$a || !keys(%$a) ) {
        #
        # get() also returns undef if the inode of a hardlink can't be read
        #
        my $raw = $new->get($name, 0, 1);
        if ( $raw && $raw->{nlinks} > 0 ) {
            if ( !inodeIsMissing($bpc, $m, $raw->{inode}) ) {
                $m->{log}->(0, "moveToOld($name): can't read inode $raw->{inode}");
                return 1;
            }
            $a = $raw;
        }
    }
    if ( (!$a || !keys(%$a)) && BackupPC::DirOps::dirHasFiles($bpc, $pathNew) ) {
        #
        # Earlier versions could make directories without an entry
        #
        $a = {
            name  => $name, type => BPC_FTYPE_DIR, mode => 0755, uid => 0, gid => 0, size => 0,
            mtime => (stat($pathNew))[9], inode => 0, nlinks => 0, compress => $m->{compress}
        };
    }
    if ( !$a || !keys(%$a) ) {
        #
        # A new file will be created.  If there is something in old, it was already moved there.
        # A directory without an entry (see below) has been moved without one too.
        #
        if ( $old && !$aOld && !oldHasFiles($bpc, $m, $name) ) {
            $m->{log}->(5, "moveToOld($name): didn't exist before");
            oldDirAdd($m, $name);
            $old->set($name, {type => BPC_FTYPE_DELETED});
        }
        return 0;
    }
    if ( $a->{type} != BPC_FTYPE_DIR ) {
        $m->{log}->(5, "moveToOld($name): type = $a->{type}, links = $a->{nlinks}");
        oldDirAdd($m, $name) if ( $old && !$aOld );
        if ( $a->{nlinks} > 0 ) {
            if ( $old && !$aOld ) {
                return 1 if ( !inodeToOld($bpc, $m, $a->{inode}, $a) );
                $old->set($name, $a, 1);
            }
            linksRemoved($m, $a->{inode}, 1, $a);
        } else {
            $m->{DeltaNew}->update($a->{compress}, $a->{digest}, -1);
            if ( $old && !$aOld && $old->set($name, $a, 1) ) {
                $m->{DeltaOld}->update($a->{compress}, $a->{digest}, 1);
            }
        }
        $new->delete($name);
        return 0;
    }

    #
    # A directory: the files on the disk are moved or removed, so write the cached attributes below it, and
    # remove them from the cache
    #
    my $errCnt  = 0;
    my $tree    = {links => {}, dirs => [$name]};
    my $readErr = $ReadErrCnt;
    treeInfo($bpc, $m, $name, $a->{compress}, $tree);
    if ( $ReadErrCnt != $readErr ) {
        $m->{log}->(0, "moveToOld($name): can't read the attributes below $pathNew");
        return 1;
    }
    if ( flushTree($new, $tree->{dirs}) ) {
        $m->{log}->(0, "moveToOld($name): can't write the attributes below $pathNew");
        return 1;
    }
    if ( !$old || $aOld && $aOld->{type} != BPC_FTYPE_DIR ) {
        #
        # old has something else here, so this directory was created later
        #
        $m->{log}->(3, "moveToOld($name): deleting $pathNew");
        BackupPC::DirOps::RmTreeQuiet($bpc, $pathNew, $a->{compress}, $m->{DeltaNew}, $new);
        $new->delete($name);
        return 0;
    }
    my $pathOld = $old->getFullMangledPath($name);
    my $inOld   = -e $pathOld;
    if ( !$inOld && $old->can("keepDeleted") ) {
        if ( flushTree($old, $tree->{dirs}) ) {
            $m->{log}->(0, "moveToOld($name): can't write the attributes below $pathOld");
            return 1;
        }
        $inOld = -e $pathOld;
    } elsif ( !$inOld ) {
        #
        # Older versions of BackupPC::XS forget which files were created later if the attributes are written and
        # read again, so don't touch the cache
        #
        $inOld = oldDirExists($m, $name);
    }
    if ( !$inOld ) {
        #
        # Move the whole tree.  The hardlinks below it need their inodes in old too.  Write them before the
        # tree is moved, since the contents of these files would be lost if we are killed in between.
        #
        my $links = $tree->{links};
        foreach my $inode ( sort(keys(%$links)) ) {
            next if ( inodeToOld($bpc, $m, $inode) );
            $m->{log}->(0, "moveToOld($name): can't read inode $inode");
            return 1;
        }
        if ( %$links && $old->can("flushInodes") && $old->flushInodes() ) {
            $m->{log}->(0, "moveToOld($name): can't write the inodes");
            return 1;
        }
        $m->{log}->(3, "moveToOld($name): renaming $pathNew to $pathOld");
        (my $dir = $pathOld) =~ s{/[^/]*$}{};
        eval { mkpath($dir, 0, 0777) } if ( !-d $dir );
        if ( -e $pathNew && !rename($pathNew, $pathOld) ) {
            $m->{log}->(0, "moveToOld($name): can't rename $pathNew to $pathOld ($!)");
            return 1;
        }
        if (
            -e $pathOld
            && (   BackupPC::XS::DirOps::refCountAll($pathOld, $a->{compress}, -1, $m->{DeltaNew})
                || BackupPC::XS::DirOps::refCountAll($pathOld, $a->{compress}, 1, $m->{DeltaOld}))
          ) {
            $errCnt++;
            $bpc->RefCountRequestFsck($m->{client}, $_, "moveToOld") foreach ( $m->{numNew}, $m->{numOld} );
        }
        linksRemoved($m, $_, $links->{$_}) foreach ( sort(keys(%$links)) );
    } else {
        #
        # old already has other entries below this directory, for example of files that were created later
        #
        my $all = dirAttribAll($bpc, $new, $name, $a->{compress});
        $m->{log}->(3, "moveToOld($name): moving " . scalar(keys(%$all)) . " entries of $pathNew to $pathOld");
        if ( keys(%$all) != $tree->{count} ) {
            $m->{log}->(0, "moveToOld($name): can't read all the attributes below $pathNew");
            return 1;
        }
        $errCnt += BackupPC::DirOps::moveToOld($bpc, $m, "$name/$_", $all->{$_}) foreach ( sort(keys(%$all)) );
        return $errCnt if ( $errCnt );
        if ( $new->flush(0, $name) ) {
            $m->{log}->(0, "moveToOld($name): can't write the attributes below $pathOld");
            return 1;
        }
        BackupPC::DirOps::RmTreeQuiet($bpc, $pathNew, $a->{compress}, $m->{DeltaNew}, $new);
    }
    if ( !$a->{noAttrib} ) {
        oldDirAdd($m, $name)    if ( !$aOld );
        $old->set($name, $a, 1) if ( !$aOld );
        $new->delete($name);
    }
    $bpc->flushXSLibMesgs();
    return $errCnt;
}

#
# Remember that the previous backup got an entry in the directory of $name, and check whether there is one in $name
# or below it.  This is only necessary with older versions of BackupPC::XS, see above.
#
sub oldDirAdd
{
    my($m, $name) = @_;
    my $tree = $m->{oldDirs};

    return if ( !$tree || $m->{AttrOld}->can("keepDeleted") );
    my @elts = grep { $_ ne "" } split(m{/}, $name);
    pop(@elts);
    $tree = $tree->{$_} ||= {} foreach ( @elts );
}

sub oldDirExists
{
    my($m, $name) = @_;
    my $tree = $m->{oldDirs};

    foreach my $elt ( grep { $_ ne "" } split(m{/}, $name) ) {
        $tree = $tree->{$elt} || return 0;
    }
    return 1;
}

#
# Returns true if the previous backup already has files below $name
#
sub oldHasFiles
{
    my($bpc, $m, $name) = @_;

    return 1 if ( $name =~ m{[^/]} ? oldDirExists($m, $name) : %{$m->{oldDirs} || {}} );
    return dirHasFiles($bpc, $m->{AttrOld}->getFullMangledPath($name));
}

#
# The number of errors in BackupPC::XS since the last call.  BackupPC::XS resets its counter, so programs that
# report it at their end have to add $XSErrCnt.
#
sub xsErrorCnt
{
    my $cnt = BackupPC::XS::Lib::logErrorCntGet();

    $XSErrCnt += $cnt;
    return $cnt;
}

#
# Write the cached attributes of a directory and everything below it, and remove them from the cache.  $dirs are
# this directory and all the ones below it; before BackupPC::XS 0.64, flush() only handles one of them at a time.
# Returns the number of errors.
#
sub flushTree
{
    my($attr, $dirs) = @_;

    return $attr->flush(0, $dirs->[0]) if ( $attr->can("setFlushFirst") );
    if ( @$dirs <= $FlushTreeMax ) {
        $attr->flush(0, $_) foreach ( @$dirs );
    } else {
        $attr->flush(1);
    }
    return 0;
}

#
# Copy an inode of the new backup to old, if it isn't there.  $a are its attributes if it's missing.  Returns 0 if
# it can't be read.
#
sub inodeToOld
{
    my($bpc, $m, $inode, $a) = @_;

    return 1 if ( $m->{AttrOld}->getInode($inode) );
    my $aInode = $m->{AttrNew}->getInode($inode);
    $aInode = $a if ( !$aInode && $a && (length($a->{digest}) || $a->{size} == 0) );
    if ( !$aInode ) {
        $m->{log}->(0, "inodeToOld: inode $inode is missing in backup $m->{numNew}");
        return inodeIsMissing($bpc, $m, $inode);
    }
    $m->{AttrOld}->setInode($inode, $aInode);
    $m->{DeltaOld}->update($aInode->{compress}, $aInode->{digest}, 1);
    return 1;
}

#
# Returns 1 if an inode really doesn't exist in the new backup.  Then the contents of these files are lost already.
# A read error is something else: the attribute cache gives the same result, but the inode can still be there.
#
sub inodeIsMissing
{
    my($bpc, $m, $inode) = @_;
    my $dir  = sprintf("%s/pc/%s/%s/inode/%02x", $bpc->TopDir(), $m->{client}, $m->{numNew}, ($inode >> 17) & 0x7f);
    my $name = sprintf("attrib%02x", ($inode >> 10) & 0x7f);

    opendir(my $dh, $dir) || return $!{ENOENT} ? 1 : 0;
    my @files = grep { /^${name}_[\da-f]{2,}$/ } readdir($dh);
    closedir($dh);
    foreach my $file ( @files ) {
        my $attr = BackupPC::XS::Attrib::new($m->{compress});
        return 0 if ( !$attr->read($dir, $file) || grep { $_->{inode} == $inode } values(%{$attr->get() || {}}) );
    }
    return 1;
}

#
# $cnt links to an inode were removed from the new backup
#
sub linksRemoved
{
    my($m, $inode, $cnt, $a) = @_;
    my $aInode = $m->{AttrNew}->getInode($inode) || $a;

    return if ( !$aInode );
    $aInode->{nlinks} -= $cnt;
    if ( $aInode->{nlinks} <= 0 ) {
        $m->{AttrNew}->deleteInode($inode);
        $m->{DeltaNew}->update($aInode->{compress}, $aInode->{digest}, -1);
    } else {
        $m->{AttrNew}->setInode($inode, $aInode);
    }
}

#
# Get the names of all directories below a directory of the new backup, and the number of links to each inode
#
sub treeInfo
{
    my($bpc, $m, $name, $compress, $tree) = @_;
    my $all = dirAttribAll($bpc, $m->{AttrNew}, $name, $compress);

    $tree->{count} = keys(%$all) if ( !defined($tree->{count}) );
    foreach my $file ( keys(%$all) ) {
        my $a = $all->{$file};
        if ( $a->{type} == BPC_FTYPE_DIR ) {
            push(@{$tree->{dirs}}, "$name/$file");
            treeInfo($bpc, $m, "$name/$file", $compress, $tree);
        } elsif ( $a->{nlinks} > 0 ) {
            $tree->{links}{$a->{inode}}++;
        }
    }
}

sub find
{
    my($bpc, $param, $dir, $dontDoCwd) = @_;

    my $entries = BackupPC::DirOps::dirRead($bpc, $dir, {inode => 1, type => 1});
    foreach my $f ( @$entries ) {
        next if ( $f->{name} eq ".." || $f->{name} eq "." && $dontDoCwd );
        $param->{wanted}($f->{name}, "$dir/$f->{name}");
        next if ( $f->{type} != BPC_DT_DIR || $f->{name} eq "." );
        BackupPC::DirOps::find($bpc, $param, "$dir/$f->{name}", 1);
    }
}

#
# If a program was killed while it replaced an attrib file, there are two of them in the directory, and only the
# newest one counts.  Given the names of all the files of a directory, returns a hashref with the older ones.
#
sub oldAttribFiles
{
    my($dir, @names) = @_;
    my(%files, %old);

    foreach my $name ( @names ) {
        push(@{$files{$1}}, $name) if ( $name =~ /^(attrib[\da-f]{0,2})_[\da-f]+$/ );
    }
    foreach my $list ( grep({ @$_ > 1 } values(%files)) ) {
        my %time  = map({ $_ => (Time::HiRes::stat("$dir/$_"))[9] || 0 } @$list);
        my @order = sort({ $time{$b} <=> $time{$a} } @$list);
        $old{$_} = 1 foreach ( @order[1 .. $#order] );
    }
    return \%old;
}

#
# Stripped down from File::Path.  In particular we don't print
# many warnings and we try three times to delete each directory
# and file -- for some reason the original File::Path rmtree
# didn't always completely remove a directory tree on a NetApp.
#
# This routine updates the reference counts every time it
# encounters an attrib file (unless $compress < 0), assuming
# $deltaInfo is passed as a BackupPC::XS::DeltaRefCnt::new()
# object.
#
# The $compress argument has three values:
#  >0   compression is on; reference counts will be updated
#           for every attrib file encountered
#   0   compression is off; reference counts will be updated
#           for every attrib file encountered
#  -1   no reference count updating, except for attrib files
# <-1   no reference count updating
#
# This function restores the original cwd after running.
#
# progressCB is an optional callback that is called once per attrib
# file with an argument giving the count of files that have been deleted
# (ie: the count of files in attrib, not actual disk-based files).
#
sub RmTreeQuiet
{
    my($bpc, $roots, $compress, $deltaInfo, $attrCache, $progressCB) = @_;

    my($cwd) = Cwd::fastcwd();
    $cwd = $1 if ( $cwd =~ /(.*)/ );
    my $ret = BackupPC::DirOps::RmTreeQuietInner($bpc, $cwd, $roots, $compress, $deltaInfo, $attrCache, $progressCB);
    chdir($cwd) if ( $cwd );
    return $ret;
}

sub RmTreeQuietInner
{
    my($bpc, $cwd, $roots, $compress, $deltaInfo, $attrCache, $progressCB) = @_;
    my(@files, $root);

    if ( defined($roots) && length($roots) ) {
        $roots = [$roots] unless ref $roots;
    } else {
        print(STDERR "RmTreeQuietInner: No root path(s) specified\n");
        return 1;
    }
    my $oldAttrib = $attrCache ? oldAttribFiles(".", @$roots) : {};
    foreach $root ( @$roots ) {
        my($path, $name);
        $root =~ s{/+$}{};
        if ( $root =~ m{(.*)/(.*)} ) {
            $path = $1;
            $name = $2;
            if ( !-d $path ) {
                print(STDERR "RmTreeQuietInner: $cwd/$path isn't a directory (while removing $root)\n");
                return 1;
            }
            if ( !chdir($path) ) {
                print(STDERR "RmTreeQuietInner: can't chdir to $cwd/$path (while removing $root)\n");
                return 1;
            }
        } else {
            $path = ".";
            $name = $root;
        }

        #
        # If this is an attrib file then we need to open it to
        # update the reference counts if the caller wants us to
        #
        if ( $compress >= -1 && $name =~ /^attrib/ && -f $name ) {
            if ( $deltaInfo ) {
                my $attr = BackupPC::XS::Attrib::new($compress);
                if ( !$attr->read(".", $name) ) {
                    print(STDERR "Can't read attribute file in $cwd/$path/$name\n");
                }
                if ( $name eq "attrib" && !-e $name ) {
                    #
                    # an old-style attrib file gets another name when it is read
                    #
                    $name .= "_" . (length($attr->digest()) ? unpack("H*", $attr->digest()) : "0");
                }
                #
                # Only change the counts if the file is removed, otherwise this would be done again if the
                # removal is repeated
                #
                if ( !unlink($name) && !unlink($name) ) {
                    print(STDERR "Can't remove $cwd/$path/$name: $!\n");
                    next;
                }
                my $fileCnt = 0;
                my $d       = $attr->digest();

                $deltaInfo->update($compress, $d, -1) if ( $deltaInfo && length($d) );
                if ( $compress >= 0 ) {
                    my $idx = 0;
                    my $a;
                    while ( 1 ) {
                        ($a, $idx) = $attr->iterate($idx);
                        last if ( !defined($a) );
                        $fileCnt++;
                        $deltaInfo->update($compress, $a->{digest}, -1)
                          if ( $deltaInfo && length($a->{digest}) );
                        next if ( $a->{nlinks} == 0 || !$deltaInfo || !$attrCache || $oldAttrib->{$root} );
                        #
                        # If caller supplied deltaInfo and attrCache then updated the inodes too
                        #
                        my $aInode = $attrCache->getInode($a->{inode}) || next;
                        $aInode->{nlinks}--;
                        if ( $aInode->{nlinks} <= 0 ) {
                            $deltaInfo->update($compress, $aInode->{digest}, -1);
                            $attrCache->deleteInode($a->{inode});
                        } else {
                            $attrCache->setInode($a->{inode}, $aInode);
                        }
                    }
                }
                &$progressCB($fileCnt) if ( ref($progressCB) eq 'CODE' );
                next;
            } else {
                #
                # the callback should know it's directories, not files in the non-ref
                # counting case
                #
                &$progressCB(1) if ( ref($progressCB) eq 'CODE' );
            }
        }
        if ( $compress < -1 && ref($progressCB) eq 'CODE' ) {
            #
            # Do progress counting in the non-ref count case
            # (the callback should know it's directories, not files)
            #
            &$progressCB(1) if ( ref($progressCB) eq 'CODE' );
        }

        #
        # Try first to simply unlink the file: this avoids an
        # extra stat for every file.  If it fails (which it
        # will for directories), check if it is a directory and
        # then recurse.
        #
        if ( !unlink($name) ) {
            if ( -d $name ) {
                if ( !chdir($name) ) {
                    print(STDERR "RmTreeQuietInner: can't chdir to $name (while removing $root)\n");
                    return 1;
                }
                my $d = BackupPC::DirOps::dirReadNames($bpc, ".");
                if ( !defined($d) ) {
                    print(STDERR "Can't read $cwd/$path/$name: $!\n");
                } else {
                    @files = grep $_ !~ /^\.{1,2}$/, @$d;
                    BackupPC::DirOps::RmTreeQuietInner($bpc, "$cwd/$name", \@files, $compress, $deltaInfo, $attrCache,
                        $progressCB);
                    if ( !chdir("..") ) {
                        print(STDERR "RmTreeQuietInner: can't chdir .. (while removing $root)\n");
                        return 1;
                    }
                    rmdir($name) || rmdir($name);
                }
            } else {
                #
                # just try again
                #
                unlink($name) || unlink($name);
            }
        }
    }
    return 0;
}

1;
