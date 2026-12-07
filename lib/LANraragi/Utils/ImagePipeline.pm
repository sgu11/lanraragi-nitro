package LANraragi::Utils::ImagePipeline;

use v5.36;
use strict;
use warnings;
use Config;
use Digest::SHA qw(sha256_hex);
use File::Path qw(make_path);
use Fcntl qw(:flock);
use File::Temp;
use Mojo::IOLoop;
use Mojo::IOLoop::Subprocess;
use Mojo::Promise;
use Storable qw(nfreeze thaw nstore retrieve);
use POSIX qw(WNOHANG);
use Time::HiRes qw(time sleep);
use LANraragi::Utils::TempFolder qw(get_temp);

# Two shared execution slots bound image CPU/RSS across all web workers. Each
# parent runs at most one child, so a fork cannot inherit another child's locks.
my %INFLIGHT;
my $PID = $$;
my $RUNNING = 0;

sub _try_lock ($path) {
    open my $fh, '>>', $path or die "Cannot open image transform lock: $!\n";
    return $fh if flock($fh, LOCK_EX | LOCK_NB);
    close $fh;
    return;
}

sub _fresh_compute ($request, $result) {
    # This fork only launches Perl. Native decoders never run in an interpreter
    # that inherited another worker's libvips threads or operation state.
    # Return only a sentinel over the Subprocess pipe so the parent reads the
    # multi-MB image from $result once instead of double-serializing via nfreeze/thaw.
    my $status = system {$^X} $^X, (map { ('-I', $_) } grep { !ref($_) } @INC),
        '-MLANraragi::Utils::ImagePipelineWorker', '-e',
        'LANraragi::Utils::ImagePipelineWorker::run(@ARGV)', $request, $result;
    die "Image worker exited unsuccessfully\n" if $status != 0;
    return 1;
}

sub _slot_count {
    my $slots = $ENV{LRR_IMAGE_PIPELINE_SLOTS} // 2;
    return $slots =~ /^\d+$/ && $slots >= 1 && $slots <= 8 ? $slots : 2;
}

sub _worker_seconds {
    my $seconds = $ENV{LRR_IMAGE_WORKER_TIMEOUT} // 60;
    return $seconds =~ /^\d+$/ && $seconds >= 1 && $seconds <= 120 ? $seconds : 60;
}

# Thumbnail/background callers also need a fresh native decoder and a deadline.
sub run_sync ($job) {
    my $request = File::Temp->new(DIR => get_temp(), UNLINK => 1);
    my $output = File::Temp->new(DIR => get_temp(), UNLINK => 1);
    nstore($job, "$request");
    my $pid = fork;
    die "Cannot start image worker: $!\n" unless defined $pid;
    if (!$pid) {
        POSIX::setpgid(0, 0) unless $Config{d_pseudofork};
        exec {$^X} $^X, (map { ('-I', $_) } grep { !ref($_) } @INC),
            '-MLANraragi::Utils::ImagePipelineWorker', '-e',
            'LANraragi::Utils::ImagePipelineWorker::run(@ARGV)', "$request", "$output"
            or POSIX::_exit(1);
    }
    my $deadline = time() + _worker_seconds();
    while (waitpid($pid, WNOHANG) == 0) {
        if (time() >= $deadline) {
            kill 'KILL', -$pid unless $Config{d_pseudofork};
            kill 'KILL', $pid;
            waitpid($pid, 0);
            die "Image processing exceeded its time limit\n";
        }
        sleep 0.05;
    }
    die "Image worker exited unsuccessfully\n" if $? != 0;
    my $response = retrieve("$output");
    die $response->{error} if $response->{error};
    return $response->{result};
}

sub run_p ( $key, $lookup, $compute, $job = undef ) {
    if ($PID != $$) { %INFLIGHT = (); $RUNNING = 0; $PID = $$; }
    return $INFLIGHT{$key} if $INFLIGHT{$key};
    my $cached = $lookup->();
    return Mojo::Promise->resolve($cached) if defined $cached;
    # The parent owns temporary files, including when a timed-out child is killed.
    my ($request, $output);
    if ($job) {
        $request = File::Temp->new(DIR => get_temp(), UNLINK => 1);
        $output = File::Temp->new(DIR => get_temp(), UNLINK => 1);
        nstore($job, "$request");
    }
    # Mojolicious subprocesses cannot use Windows fork emulation.
    return Mojo::Promise->new->resolve($job ? run_sync($job) : $compute->()) if $Config{d_pseudofork};

    my $dir = get_temp() . '/image-transform-locks';
    make_path($dir) unless -d $dir;
    my $lock_path = "$dir/" . sha256_hex($key);
    my $deadline = time() + 30;
    my $promise = Mojo::Promise->new;
    my $poll;
    $poll = sub {
        my $ok = eval {
            my $cached = $lookup->();
            if (defined $cached) {
                $poll = undef;
                $promise->resolve($cached);
                return;
            }
            die "Timed out waiting for image processing capacity\n" if time() >= $deadline;
            my $lock = !$RUNNING ? _try_lock($lock_path) : undef;
            my $slot;
            if ($lock) {
                for my $index (0 .. _slot_count() - 1) {
                    $slot = _try_lock("$dir/slot-$index");
                    last if $slot;
                }
            }
            if ($lock && $slot) {
                $RUNNING = 1;
                $poll = undef;
                my $child = Mojo::IOLoop::Subprocess->new(serialize => \&nfreeze, deserialize => \&thaw);
                my $timer;
                my $expired = 0;
                $child->on(spawn => sub ($process) {
                    $timer = Mojo::IOLoop->timer(_worker_seconds() => sub {
                        $expired = 1;
                        # The child owns a process group, including its fresh
                        # interpreter. Kill both before releasing the slot.
                        kill 'KILL', -$process->pid;
                        kill 'KILL', $process->pid;
                    });
                });
                $child->run_p(sub {
                    POSIX::setpgid(0, 0) unless $Config{d_pseudofork};
                    return _fresh_compute("$request", "$output") if $job;
                    my $cached = $lookup->();
                    return defined $cached ? $cached : $compute->();
                })->then(sub {
                    my $result = shift;
                    Mojo::IOLoop->remove($timer) if defined $timer;
                    close $lock;
                    close $slot;
                    $RUNNING = 0;
                    if ($expired) {
                        $promise->reject("Image processing exceeded its time limit\n");
                        return;
                    }
                    if ($job) {
                        my $response = eval { retrieve("$output") };
                        if (!$response || $@) {
                            $promise->reject($@ || "Image worker exited unsuccessfully\n");
                            return;
                        }
                        if ($response->{error}) {
                            $promise->reject($response->{error});
                            return;
                        }
                        $result = $response->{result};
                    }
                    $promise->resolve($result);
                    return;
                })->catch(sub {
                    Mojo::IOLoop->remove($timer) if defined $timer;
                    close $lock;
                    close $slot;
                    $RUNNING = 0;
                    if ($expired) { $promise->reject("Image processing exceeded its time limit\n"); }
                    else { $promise->reject(@_); }
                    return;
                });
            } else {
                close $lock if $lock;
                Mojo::IOLoop->timer(0.05 => $poll);
            }
            1;
        };
        if (!$ok && $@) { $poll = undef; $promise->reject($@); }
    };
    Mojo::IOLoop->next_tick($poll);
    my $result = $promise->finally(sub {
        delete $INFLIGHT{$key};
        $request = $output = undef;
        return;
    });
    $INFLIGHT{$key} = $result;
    return $result;
}

1;
