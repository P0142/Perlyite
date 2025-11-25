/// PERLYITE_AGENT

function RegisterCommands(listenerType)
{

/// Commands Here

    let cmd_cd = ax.create_command("cd", "Change directory", "cd /etc", "Task: change directory");
    cmd_cd.addArgString("path", true);
    
    let cmd_pwd = ax.create_command("pwd", "Print working directory", "pwd", "Task: print working directory");

    let cmd_id = ax.create_command("id", "Display user and group information", "id", "Task: show id");

    let cmd_ls = ax.create_command("ls", "Get list of files and directories in path", "ls /", "Task: list directory");
    cmd_ls.addArgString("path", false);

    let cmd_cat = ax.create_command("cat", "Read the specified file", "cat /etc/passwd", "Task: read file");
    cmd_cat.addArgString("path", true);

    let cmd_rm = ax.create_command("rm", "Remove file or directory", "rm /path/file.txt", "Task: remove");
    cmd_rm.addArgString("path", true);

    let cmd_upload = ax.create_command("upload", "Upload files", "upload /local/path/file.txt /remote/path/file.txt", "Task: upload");
    cmd_upload.addArgFile("local_file", true);
    cmd_upload.addArgString("remote_path", true);

    let cmd_download = ax.create_command("download", "Download files", "download /path/file.txt", "Task: download");
    cmd_download.addArgString("file", true);

    let cmd_run = ax.create_command("run", "Run executable and receive output", "run whoami /all", "Task: run executable");
    cmd_run.addArgString("executable", true);
    cmd_run.addArgString("args", false);

    let cmd_runfd = ax.create_command("runfd", "Load binary from server and execute with memfd", "runfd /tools/nmap -v -p 80,443 localhost", "Task: execute in memory");
    cmd_runfd.addArgFile("binary_file", true);
    cmd_runfd.addArgString("args", false);

    let cmd_sleep = ax.create_command("sleep", "Sets sleep time", "sleep 30m5s 10", "Task: set sleep");
    cmd_sleep.addArgString("sleep", true, "Time in '%h%m%s' format or number of seconds");
    cmd_sleep.addArgInt("jitter", false, "Max random amount of time in % added to sleep");

    let cmd_jobs = ax.create_command("jobs", "List all running background jobs", "jobs", "Task: list jobs");

    let cmd_jobout = ax.create_command("jobout", "Get current output from a running job", "jobout 1", "Task: get job output");
    cmd_jobout.addArgString("job_id", true);

    let cmd_jobkill = ax.create_command("jobkill", "Kill a running job and get output", "jobkill 1", "Task: kill job");
    cmd_jobkill.addArgString("job_id", true);

    let _cmd_socks_start = ax.create_command("start", "Start a SOCKS5 proxy server and listen on a specified port", "socks start 1080");
    _cmd_socks_start.addArgFlagString("-h", "address", "Listening interface address", "0.0.0.0");
    _cmd_socks_start.addArgInt("port", true, "Listen port");
    _cmd_socks_start.addArgBool("-auth", "Enable User/Password authentication for SOCKS5");
    _cmd_socks_start.addArgString("username", false, "Username for SOCKS5 proxy");
    _cmd_socks_start.addArgString("password", false, "Password for SOCKS5 proxy");
    
    let _cmd_socks_stop = ax.create_command("stop", "Stop a SOCKS5 proxy server", "socks stop 1080");
    _cmd_socks_stop.addArgInt("port", true, "Port of the SOCKS5 server to stop");
    
    let cmd_socks = ax.create_command("socks", "Manage SOCKS5 proxy tunnels");
    cmd_socks.addSubCommands([_cmd_socks_start, _cmd_socks_stop]);

    let _cmd_lportfwd_start = ax.create_command("start", "Start local port forwarding from server via agent", "lportfwd start 8080 192.168.1.10 80");
    _cmd_lportfwd_start.addArgFlagString("-lhost", "lhost", "Listening interface address on server", "0.0.0.0");
    _cmd_lportfwd_start.addArgInt("lport", true, "Listen port on server");
    _cmd_lportfwd_start.addArgString("fwdhost", true, "Remote forwarding address");
    _cmd_lportfwd_start.addArgInt("fwdport", true, "Remote forwarding port");
    
    let _cmd_lportfwd_stop = ax.create_command("stop", "Stop local port forwarding", "lportfwd stop 8080");
    _cmd_lportfwd_stop.addArgInt("lport", true, "Port to stop forwarding on");
    
    let cmd_lportfwd = ax.create_command("lportfwd", "Manage local port forwarding");
    cmd_lportfwd.addSubCommands([_cmd_lportfwd_start, _cmd_lportfwd_stop]);

    let _cmd_rportfwd_start = ax.create_command("start", "Start reverse port forwarding from agent via server", "rportfwd start 8080 10.10.10.14 80");
    _cmd_rportfwd_start.addArgInt("lport", true, "Listen port on agent");
    _cmd_rportfwd_start.addArgString("fwdhost", true, "Remote forwarding address");
    _cmd_rportfwd_start.addArgInt("fwdport", true, "Remote forwarding port");
    
    let _cmd_rportfwd_stop = ax.create_command("stop", "Stop reverse port forwarding", "rportfwd stop 8080");
    _cmd_rportfwd_stop.addArgInt("lport", true, "Port to stop forwarding on");
    
    let cmd_rportfwd = ax.create_command("rportfwd", "Manage reverse port forwarding");
    cmd_rportfwd.addSubCommands([_cmd_rportfwd_start, _cmd_rportfwd_stop]);

    let cmd_ps = ax.create_command("ps", "List running processes", "ps", "Task: list processes");

    let cmd_kill = ax.create_command("kill", "Kill a process by PID", "kill 1234", "Task: kill process");
    cmd_kill.addArgInt("pid", true);

    let cmd_terminate = ax.create_command("terminate", "Terminate the agent process", "terminate", "Task: terminate agent");

    if(listenerType == "PerlyiteHTTP") {
        let commands_external = ax.create_commands_group("perlyite", [cmd_cat, cmd_cd, cmd_pwd, cmd_id, cmd_ls, cmd_run, cmd_upload, cmd_download, cmd_rm, cmd_runfd, cmd_sleep, cmd_jobs, cmd_jobout, cmd_jobkill, cmd_socks, cmd_lportfwd, cmd_rportfwd, cmd_ps, cmd_kill, cmd_terminate] );

        return { commands_linux: commands_external }
    }
    return ax.create_commands_group("none",[]);
}

function GenerateUI(listenerType)
{
    let container = form.create_container()

    let panel = form.create_panel()

    return {
        ui_panel: panel,
        ui_container: container
    }
}
