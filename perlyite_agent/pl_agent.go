package main

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"strconv"
	"strings"
	"time"

	adaptix "github.com/Adaptix-Framework/axc2"
)

func AgentGenerateProfile(agentConfig string, listenerWM string, listenerMap map[string]any) ([]byte, error) {
	return nil, nil
}

func AgentGenerateBuild(agentConfig string, agentProfile []byte, listenerMap map[string]any) ([]byte, string, error) {
	var (
		Filename     string
		buildContent []byte
	)

	// Получаем нужные параметры подключения
	callbackHost, callbackPort, _ := net.SplitHostPort(strings.TrimSpace(listenerMap["callback_address"].(string)))

	// Собираем агента
	currentDir := ModuleDir
	Filename = "perlyite.pl"

	agentContentBytes, err := os.ReadFile(currentDir + "/src_perlyite/perlyite.pl")
	if err != nil {
		return nil, "", err
	}

	agentContent := string(agentContentBytes)

	agentContent = strings.ReplaceAll(agentContent, "<CALLBACK_HOST>", callbackHost)
	agentContent = strings.ReplaceAll(agentContent, "<CALLBACK_PORT>", callbackPort)
	//agentContent = strings.ReplaceAll(agentContent, "<WATERMARK>", AgentWatermark)

	buildContent = []byte(agentContent)

	return buildContent, Filename, nil
}

type InitialData struct {
	Domain      string `json:"domain"`
	Username    string `json:"username"`
	Computer    string `json:"computer"`
	InternalIP  string `json:"internal_ip"`
	ProcessName string `json:"process_name"`
	PID         int    `json:"pid"`
	Sleep       int    `json:"sleep"`
	Jitter      int    `json:"jitter"`
}

func CreateAgent(initialData []byte) (adaptix.AgentData, error) {
	var agentData adaptix.AgentData

	var parsedData InitialData
	err := json.Unmarshal(initialData, &parsedData)
	if err != nil {
		return agentData, err
	}

	// Fill data: domain, computer, username, internalip
	agentData.Domain = parsedData.Domain
	agentData.Username = parsedData.Username
	agentData.Computer = parsedData.Computer
	agentData.InternalIP = parsedData.InternalIP
	agentData.Os = OS_LINUX

	// Set process info and sleep configuration
	agentData.Process = parsedData.ProcessName
	agentData.Pid = fmt.Sprintf("%d", parsedData.PID)
	agentData.Sleep = uint(parsedData.Sleep)
	agentData.Jitter = uint(parsedData.Jitter)

	// Мы не шифруем данные
	agentData.SessionKey = []byte("NULL")

	return agentData, nil
}

func AgentEncryptData(data []byte, key []byte) ([]byte, error) {
	return data, nil
}

func AgentDecryptData(data []byte, key []byte) ([]byte, error) {
	return data, nil
}

/// TASKS

type AgentTaskData struct {
	TaskId   string `json:"task_id"`
	TaskData []byte `json:"task_data"`
}

func PackTasks(agentData adaptix.AgentData, tasksArray []adaptix.TaskData) ([]byte, error) {
	var tasks []AgentTaskData

	for _, task := range tasksArray {
		tasks = append(tasks, AgentTaskData{
			TaskId:   task.TaskId,
			TaskData: task.Data,
		})
	}

	packData, err := json.Marshal(tasks)

	if err != nil {
		return nil, err
	}

	return packData, nil
}

func PackPivotTasks(pivotId string, data []byte) ([]byte, error) {
	return nil, errors.New("Perlyite agent does not support pivots yet")
}

func CreateTask(ts Teamserver, agent adaptix.AgentData, args map[string]any) (adaptix.TaskData, adaptix.ConsoleMessageData, error) {
	var (
		taskData    adaptix.TaskData
		messageData adaptix.ConsoleMessageData
		err         error
	)

	command, ok := args["command"].(string)
	if !ok {
		return taskData, messageData, errors.New("'command' must be set")
	}
	// subcommand, _ := args["subcommand"].(string)

	taskData = adaptix.TaskData{
		Type: TYPE_TASK,
		Sync: true,
	}

	messageData = adaptix.ConsoleMessageData{
		Status: MESSAGE_INFO,
		Text:   "",
	}
	messageData.Message, _ = args["message"].(string)

	commandData := make(map[string]any)

	commandData["command"] = command

	switch command {
	case "cat":
		path, ok := args["path"].(string)
		if !ok {
			err = errors.New("paramter 'path' must be set")
			goto RET
		}
		commandData["path"] = path
	case "rm":
		path, ok := args["path"].(string)
		if !ok {
			err = errors.New("parameter 'path' must be set")
			goto RET
		}
		commandData["path"] = path
	case "runfd":
		binaryFile, ok := args["binary_file"].(string)
		if !ok {
			err = errors.New("parameter 'binary_file' must be set")
			goto RET
		}
		// Binary file is already base64-encoded by the framework
		commandData["binary"] = binaryFile
		if cmdArgs, ok := args["args"].(string); ok {
			commandData["args"] = cmdArgs
		}
	case "sleep":
		var (
			sleepTime  int
			jitter     float64
			jitterTime int
			jitterOk   bool
		)
		sleep, sleepOk := args["sleep"].(string)
		if !sleepOk {
			err = errors.New("parameter 'sleep' must be set")
			goto RET
		}
		jitter, jitterOk = args["jitter"].(float64)
		jitterTime = int(jitter)

		sleepInt, parseErr := strconv.Atoi(sleep)
		if parseErr == nil {
			sleepTime = sleepInt
		} else {
			t, parseErr := time.ParseDuration(sleep)
			if parseErr == nil {
				sleepTime = int(t.Seconds())
			} else {
				err = errors.New("sleep must be in '%h%m%s' format or number of seconds")
				goto RET
			}
		}
		messageData.Message = fmt.Sprintf("Task: sleep to %v", sleep)

		if jitterOk {
			if jitterTime < 0 || jitterTime > 100 {
				err = errors.New("jitterTime must be from 0 to 100")
				goto RET
			}
			messageData.Message = fmt.Sprintf("Task: sleep to %v with %v%% jitter", sleep, jitterTime)
		}

		commandData["sleep"] = sleepTime
		commandData["jitter"] = jitterTime
	case "ps":
		// ps takes no arguments
	case "kill":
		pid, ok := args["pid"].(float64)
		if !ok {
			err = errors.New("parameter 'pid' must be set")
			goto RET
		}
		commandData["pid"] = int(pid)
	case "terminate":
		// terminate takes no arguments
	case "ls":
		// path is optional for ls, use current directory if not provided
		if path, ok := args["path"].(string); ok {
			commandData["path"] = path
		}
	case "cd":
		path, ok := args["path"].(string)
		if !ok {
			err = errors.New("parameter 'path' must be set")
			goto RET
		}
		commandData["path"] = path
	case "pwd":
		// pwd takes no arguments
	case "id":
		// id takes no arguments
	case "jobs":
		// jobs takes no arguments
	case "jobout":
		jobId, ok := args["job_id"].(string)
		if !ok {
			err = errors.New("parameter 'job_id' must be set")
			goto RET
		}
		commandData["job_id"] = jobId
	case "jobkill":
		jobId, ok := args["job_id"].(string)
		if !ok {
			err = errors.New("parameter 'job_id' must be set")
			goto RET
		}
		commandData["job_id"] = jobId
	case "run":
		// Parse command line string: "executable arg1 arg2 ..."
		if cmdLine, ok := args["cmd"].(string); ok {
			// Pass the full command line to be parsed
			commandData["cmdline"] = cmdLine
		} else if executable, ok := args["executable"].(string); ok {
			commandData["executable"] = executable
			if cmdArgs, ok := args["args"].(string); ok {
				commandData["args"] = cmdArgs
			}
		} else {
			err = errors.New("parameter 'cmd' or 'executable' must be set")
			goto RET
		}
	case "download":
		path, ok := args["file"].(string)
		if !ok {
			err = errors.New("parameter 'file' must be set")
			goto RET
		}
		commandData["path"] = path
	case "upload":
		remotePath, ok := args["remote_path"].(string)
		if !ok {
			err = errors.New("parameter 'remote_path' must be set")
			goto RET
		}

		// Try to get file content - can be from file_id or local_file
		var fileContent []byte

		if fileId, ok := args["file_id"].(string); ok && fileId != "" {
			fileContent, err = ts.TsUploadGetFileContent(fileId)
			if err != nil {
				// Don't goto RET yet, try local_file
			}
		}

		// If file_id failed or wasn't provided, try local_file (base64 encoded)
		if len(fileContent) == 0 {
			if localFile, ok := args["local_file"].(string); ok && localFile != "" {
				fileContent, err = base64.StdEncoding.DecodeString(localFile)
				if err != nil {
					goto RET
				}
			} else {
				err = errors.New("parameter 'file_id' or 'local_file' must be set")
				goto RET
			}
		}

		// Base64 encode for JSON transport
		base64Content := base64.StdEncoding.EncodeToString(fileContent)
		commandData["path"] = remotePath
		commandData["content"] = base64Content
	case "socks":
		taskData.Type = TYPE_TUNNEL

		subcommand, ok := args["subcommand"].(string)
		if !ok {
			err = errors.New("parameter 'subcommand' must be set")
			goto RET
		}

		portFloat, ok := args["port"].(float64)
		if !ok {
			err = errors.New("parameter 'port' must be set")
			goto RET
		}
		port := int(portFloat)
		if port < 1 || port > 65535 {
			err = errors.New("port must be from 1 to 65535")
			goto RET
		}

		if subcommand == "start" {
			// Address is optional, defaults to 0.0.0.0
			address, ok := args["address"].(string)
			if !ok {
				address = "0.0.0.0"
			}

			// Check if authentication is enabled
			auth, _ := args["-auth"].(bool)
			if auth {
				username, ok := args["username"].(string)
				if !ok {
					err = errors.New("parameter 'username' must be set")
					goto RET
				}
				password, ok := args["password"].(string)
				if !ok {
					err = errors.New("parameter 'password' must be set")
					goto RET
				}
				tunnelId, err := ts.TsTunnelCreateSocks5(agent.Id, "", address, port, true, username, password)
				if err != nil {
					goto RET
				}
				taskData.TaskId, err = ts.TsTunnelStart(tunnelId)
				if err != nil {
					goto RET
				}

				taskData.Message = fmt.Sprintf("Socks5 (with Auth) server running on port %d", port)
			} else {
				tunnelId, err := ts.TsTunnelCreateSocks5(agent.Id, "", address, port, false, "", "")
				if err != nil {
					goto RET
				}
				taskData.TaskId, err = ts.TsTunnelStart(tunnelId)
				if err != nil {
					goto RET
				}

				taskData.Message = fmt.Sprintf("Socks5 server running on port %d", port)
			}
			taskData.MessageType = MESSAGE_SUCCESS
			taskData.ClearText = "\n"

		} else if subcommand == "stop" {
			taskData.Completed = true

			ts.TsTunnelStopSocks(agent.Id, port)

			taskData.MessageType = MESSAGE_SUCCESS
			taskData.Message = "Socks5 server has been stopped"
			taskData.ClearText = "\n"

		} else {
			err = errors.New("subcommand must be 'start' or 'stop'")
			goto RET
		}
	case "lportfwd":
		taskData.Type = TYPE_TUNNEL

		subcommand, ok := args["subcommand"].(string)
		if !ok {
			err = errors.New("parameter 'subcommand' must be set")
			goto RET
		}

		lportFloat, ok := args["lport"].(float64)
		if !ok {
			err = errors.New("parameter 'lport' must be set")
			goto RET
		}
		lport := int(lportFloat)
		if lport < 1 || lport > 65535 {
			err = errors.New("port must be from 1 to 65535")
			goto RET
		}

		if subcommand == "start" {
			lhost, ok := args["lhost"].(string)
			if !ok {
				lhost = "0.0.0.0"
			}

			fwdhost, ok := args["fwdhost"].(string)
			if !ok {
				err = errors.New("parameter 'fwdhost' must be set")
				goto RET
			}

			fwdportFloat, ok := args["fwdport"].(float64)
			if !ok {
				err = errors.New("parameter 'fwdport' must be set")
				goto RET
			}
			fwdport := int(fwdportFloat)
			if fwdport < 1 || fwdport > 65535 {
				err = errors.New("fwdport must be from 1 to 65535")
				goto RET
			}

			tunnelId, err := ts.TsTunnelCreateLportfwd(agent.Id, "", lhost, lport, fwdhost, fwdport)
			if err != nil {
				goto RET
			}
			taskData.TaskId, err = ts.TsTunnelStart(tunnelId)
			if err != nil {
				goto RET
			}

			taskData.Message = fmt.Sprintf("Local port forwarding started on %s:%d to %s:%d", lhost, lport, fwdhost, fwdport)
			taskData.MessageType = MESSAGE_SUCCESS
			taskData.ClearText = "\n"

		} else if subcommand == "stop" {
			taskData.Completed = true

			ts.TsTunnelStopLportfwd(agent.Id, lport)

			taskData.MessageType = MESSAGE_SUCCESS
			taskData.Message = fmt.Sprintf("Local port forwarding stopped on port %d", lport)
			taskData.ClearText = "\n"

		} else {
			err = errors.New("subcommand must be 'start' or 'stop'")
			goto RET
		}
	case "rportfwd":
		taskData.Type = TYPE_TUNNEL

		subcommand, ok := args["subcommand"].(string)
		if !ok {
			err = errors.New("parameter 'subcommand' must be set")
			goto RET
		}

		lportFloat, ok := args["lport"].(float64)
		if !ok {
			err = errors.New("parameter 'lport' must be set")
			goto RET
		}
		lport := int(lportFloat)
		if lport < 1 || lport > 65535 {
			err = errors.New("port must be from 1 to 65535")
			goto RET
		}

		if subcommand == "start" {
			fwdhost, ok := args["fwdhost"].(string)
			if !ok {
				err = errors.New("parameter 'fwdhost' must be set")
				goto RET
			}

			fwdportFloat, ok := args["fwdport"].(float64)
			if !ok {
				err = errors.New("parameter 'fwdport' must be set")
				goto RET
			}
			fwdport := int(fwdportFloat)
			if fwdport < 1 || fwdport > 65535 {
				err = errors.New("fwdport must be from 1 to 65535")
				goto RET
			}

			tunnelId, err := ts.TsTunnelCreateRportfwd(agent.Id, "", lport, fwdhost, fwdport)
			if err != nil {
				goto RET
			}
			taskData.TaskId, err = ts.TsTunnelStart(tunnelId)
			if err != nil {
				goto RET
			}

			taskData.Message = fmt.Sprintf("Reverse port forwarding started on port %d to %s:%d", lport, fwdhost, fwdport)
			taskData.MessageType = MESSAGE_SUCCESS
			taskData.ClearText = "\n"

		} else if subcommand == "stop" {
			taskData.Completed = true

			ts.TsTunnelStopRportfwd(agent.Id, lport)

			taskData.MessageType = MESSAGE_SUCCESS
			taskData.Message = fmt.Sprintf("Reverse port forwarding stopped on port %d", lport)
			taskData.ClearText = "\n"

		} else {
			err = errors.New("subcommand must be 'start' or 'stop'")
			goto RET
		}
	default:
		err = errors.New(fmt.Sprintf("Command '%v' not found", command))
		goto RET
	}

	taskData.Data, err = json.Marshal(commandData)
	if err != nil {
		goto RET
	}

RET:
	return taskData, messageData, err
}

type ResultData struct {
	Path    string `json:"path"`
	Command string `json:"command"`
	TaskId  string `json:"taskId"`

	// cat
	Content []byte `json:"content,omitempty"`

	// cd
	NewPath string `json:"new_path,omitempty"`

	// ls
	Files []FileInfo `json:"files,omitempty"`

	// run
	Executable string `json:"executable,omitempty"`
	Args       string `json:"args,omitempty"`
	Stdout     string `json:"stdout,omitempty"`
	Stderr     string `json:"stderr,omitempty"`
	ExitCode   int    `json:"exitCode,omitempty"`

	// pwd (and generic output)
	Output string `json:"output,omitempty"`

	// download
	FileId string `json:"file_id,omitempty"`
	Size   int64  `json:"size,omitempty"`

	// sleep
	Sleep  int `json:"sleep,omitempty"`
	Jitter int `json:"jitter,omitempty"`

	// jobs
	Jobs []JobInfo `json:"jobs,omitempty"`

	// jobout, jobkill
	JobId         int    `json:"job_id,omitempty"`
	CommandString string `json:"command_string,omitempty"`
	Status        string `json:"status,omitempty"`

	// tunnel data
	Type      int    `json:"type,omitempty"`
	ChannelId int    `json:"channel_id,omitempty"`
	Data      string `json:"data,omitempty"` // base64 encoded

	// error
	Error string `json:"error,omitempty"`
}

type JobInfo struct {
	JobId   int    `json:"job_id"`
	TaskId  string `json:"task_id"`
	Command string `json:"command"`
	Status  string `json:"status"`
	Runtime int    `json:"runtime"`
}

type FileInfo struct {
	Name          string  `json:"Name"`
	FullName      string  `json:"FullName"`
	IsDirectory   bool    `json:"IsDirectory"`
	Length        *int64  `json:"Length,omitempty"`
	LastWriteTime string  `json:"LastWriteTime"`
	Mode          string  `json:"Mode,omitempty"`
	Owner         string  `json:"Owner,omitempty"`
	Group         string  `json:"Group,omitempty"`
	Nlink         int     `json:"Nlink,omitempty"`
	Target        *string `json:"Target,omitempty"`
}

func ProcessTasksResult(ts Teamserver, agentData adaptix.AgentData, taskData adaptix.TaskData, packedData []byte) []adaptix.TaskData {
	var outTasks []adaptix.TaskData
	var resultData []ResultData

	err := json.Unmarshal(packedData, &resultData)
	if err != nil {
		return outTasks
	}

	for _, taskResult := range resultData {
		// Handle tunnel data (TYPE_PROXY_DATA = 5)
		if taskResult.Type == 5 {
			// Decode base64 data
			tunnelData, err := base64.StdEncoding.DecodeString(taskResult.Data)
			if err != nil {
				continue
			}

			// If this is empty data (connection acknowledgment), resume the tunnel
			if len(tunnelData) == 0 {
				ts.TsTunnelConnectionResume(agentData.Id, taskResult.ChannelId, false)
			} else {
				// Forward actual data to teamserver tunnel system
				ts.TsTunnelConnectionData(taskResult.ChannelId, tunnelData)
			}

			continue
		}

		// Handle tunnel commands (TYPE_TUNNEL = 3)
		if taskResult.Type == 3 {
			// Decode the command array
			var cmdArray []interface{}
			err := json.Unmarshal([]byte(taskResult.Data), &cmdArray)
			if err != nil {
				continue
			}

			if len(cmdArray) < 2 {
				continue
			}

			cmdFloat, ok := cmdArray[0].(float64)
			if !ok {
				continue
			}
			command := int(cmdFloat)

			if command == COMMAND_TUNNEL_REVERSE {
				// Reverse port forward connection notification
				if len(cmdArray) < 3 {
					continue
				}

				resultFloat, ok := cmdArray[1].(float64)
				if !ok {
					continue
				}
				result := int(resultFloat)

				channelIdFloat, ok := cmdArray[2].(float64)
				if !ok {
					continue
				}
				channelId := int(channelIdFloat)

				tunnelIdStr := taskResult.TaskId
				tunnelId, err := strconv.Atoi(tunnelIdStr)
				if err != nil {
					continue
				}

				var newTask adaptix.TaskData
				var message string
				var taskIdStr string

				if result == 0 {
					taskIdStr, message, err = ts.TsTunnelUpdateRportfwd(tunnelId, false)
				} else {
					taskIdStr, message, err = ts.TsTunnelUpdateRportfwd(tunnelId, true)
				}

				if err != nil {
					newTask.MessageType = MESSAGE_ERROR
					newTask.Message = err.Error()
				} else {
					// Notify teamserver to accept the reverse connection with the agent's channel_id
					ts.TsTunnelConnectionAccept(tunnelId, channelId)

					// Return a message task for UI feedback
					newTask.MessageType = MESSAGE_SUCCESS
					newTask.Message = message
					newTask.TaskId = taskIdStr
				}

				outTasks = append(outTasks, newTask)
				continue
			}

			continue
		}

		command := taskResult.Command

		switch command {
		case "cat":
			path := taskResult.Path
			fileContent := taskResult.Content
			task := taskData
			task.TaskId = taskResult.TaskId
			task.Message = fmt.Sprintf("'%v' file content:", path)
			task.ClearText = string(fileContent)
			outTasks = append(outTasks, task)
		case "cd":
			//path := taskResult.Path
			newPath := taskResult.NewPath
			task := taskData
			task.TaskId = taskResult.TaskId
			task.Message = fmt.Sprintf("Changed directory to: %s", newPath)
			outTasks = append(outTasks, task)

		case "ls":
			path := taskResult.Path
			files := taskResult.Files
			task := taskData
			task.TaskId = taskResult.TaskId
			task.Message = fmt.Sprintf("Directory listing for: %s", path)

			var output strings.Builder
			output.WriteString(fmt.Sprintf("%-10s %3s %10s %10s %5s %12s %s\n",
				"MODE", "LNK", "OWNER", "GROUP", "SIZE", "TIME", "NAME"))

			for _, file := range files {
				size := int64(0)
				if file.Length != nil {
					size = *file.Length
				}

				// Format: mode nlink owner group size time name [-> target]
				mode := file.Mode
				if mode == "" {
					if file.IsDirectory {
						mode = "drwxr-xr-x"
					} else {
						mode = "-rw-r--r--"
					}
				}

				nlink := file.Nlink
				if nlink == 0 {
					nlink = 1
				}

				owner := file.Owner
				if owner == "" {
					owner = "user"
				}

				group := file.Group
				if group == "" {
					group = "group"
				}

				// Parse time for display (just use as-is, it's already formatted)
				time := file.LastWriteTime
				if len(time) > 16 {
					// Convert ISO format YYYY-MM-DDTHH:MM:SS to ls format
					// Parse and reformat if needed
					time = time[5:7] + " " + time[8:10] + " " + time[11:16]
					// This gives: MM DD HH:MM
				}

				name := file.Name
				if file.Target != nil && *file.Target != "" {
					name = fmt.Sprintf("%s -> %s", name, *file.Target)
				}

				output.WriteString(fmt.Sprintf("%-10s %3d %10s %10s %5d %12s %s\n",
					mode, nlink, owner, group, size, time, name))
			}

			task.ClearText = output.String()
			outTasks = append(outTasks, task)
		case "pwd":
			currentDir := taskResult.Output
			if currentDir == "" {
				currentDir = taskResult.Path
			}
			task := taskData
			task.TaskId = taskResult.TaskId
			task.Message = "Current working directory"
			task.ClearText = currentDir
			outTasks = append(outTasks, task)
		case "id":
			idOutput := taskResult.Output
			task := taskData
			task.TaskId = taskResult.TaskId
			task.Message = "System identity information"
			task.ClearText = idOutput
			outTasks = append(outTasks, task)
		case "run":
			executable := taskResult.Executable
			args := taskResult.Args
			stdout := taskResult.Stdout
			stderr := taskResult.Stderr
			exitCode := taskResult.ExitCode

			task := taskData
			task.TaskId = taskResult.TaskId
			task.Message = fmt.Sprintf("Command executed: %s", executable)

			var output strings.Builder
			output.WriteString(fmt.Sprintf("Executable: %s\n", executable))
			if len(args) > 0 {
				output.WriteString(fmt.Sprintf("Arguments: %v\n", args))
			}
			output.WriteString(fmt.Sprintf("Exit Code: %d\n\n", exitCode))

			if stdout != "" {
				output.WriteString(fmt.Sprintf("STDOUT:\n%s\n", stdout))
			}
			if stderr != "" {
				output.WriteString(fmt.Sprintf("STDERR:\n%s\n", stderr))
			}

			task.ClearText = output.String()
			outTasks = append(outTasks, task)
		case "download":
			path := taskResult.Path
			fileContent := taskResult.Content
			fileId := taskResult.FileId
			size := taskResult.Size

			task := taskData
			task.TaskId = taskResult.TaskId

			if len(fileContent) > 0 {
				// Save downloaded file
				fileName := path
				if idx := strings.LastIndex(path, "/"); idx != -1 {
					fileName = path[idx+1:]
				}

				err := ts.TsDownloadSave(agentData.Id, fileId, fileName, fileContent)
				if err != nil {
					task.Message = fmt.Sprintf("Failed to save file: %s", err.Error())
					task.MessageType = MESSAGE_ERROR
					task.ClearText = fmt.Sprintf("Error downloading %s: %s", path, err.Error())
				} else {
					task.Message = fmt.Sprintf("Downloaded: %s (%d bytes)", fileName, size)
					task.ClearText = fmt.Sprintf("Successfully downloaded %s\nSize: %d bytes\nFile ID: %s", path, size, fileId)
				}
			} else {
				task.Message = fmt.Sprintf("Download failed: %s", path)
				task.MessageType = MESSAGE_ERROR
				task.ClearText = "File content is empty or file not found"
			}

			outTasks = append(outTasks, task)
		case "upload":
			path := taskResult.Path
			success := taskResult.Output == "success"

			task := taskData
			task.TaskId = taskResult.TaskId

			if success {
				task.Message = fmt.Sprintf("Uploaded to: %s", path)
				task.ClearText = fmt.Sprintf("Successfully uploaded file to %s", path)
			} else {
				errorMsg := taskResult.Output
				if errorMsg == "" {
					errorMsg = "Unknown error"
				}
				task.Message = fmt.Sprintf("Upload failed: %s", path)
				task.MessageType = MESSAGE_ERROR
				task.ClearText = fmt.Sprintf("Failed to upload to %s: %s", path, errorMsg)
			}

			outTasks = append(outTasks, task)
		case "rm":
			path := taskResult.Path
			success := taskResult.Output == "success"

			task := taskData
			task.TaskId = taskResult.TaskId

			if success {
				task.Message = fmt.Sprintf("Removed: %s", path)
				task.ClearText = fmt.Sprintf("Successfully removed %s", path)
			} else {
				errorMsg := taskResult.Output
				if errorMsg == "" {
					errorMsg = "Unknown error"
				}
				task.Message = fmt.Sprintf("Failed to remove: %s", path)
				task.MessageType = MESSAGE_ERROR
				task.ClearText = fmt.Sprintf("Failed to remove %s: %s", path, errorMsg)
			}

			outTasks = append(outTasks, task)
		case "runfd":
			executable := taskResult.Executable
			args := taskResult.Args
			stdout := taskResult.Stdout
			stderr := taskResult.Stderr
			exitCode := taskResult.ExitCode

			task := taskData
			task.TaskId = taskResult.TaskId
			task.Message = fmt.Sprintf("Executed in memory: %s", executable)

			var output strings.Builder
			output.WriteString(fmt.Sprintf("Binary: %s\n", executable))
			if len(args) > 0 {
				output.WriteString(fmt.Sprintf("Arguments: %v\n", args))
			}
			output.WriteString(fmt.Sprintf("Exit Code: %d\n\n", exitCode))

			if stdout != "" {
				output.WriteString(fmt.Sprintf("STDOUT:\n%s\n", stdout))
			}
			if stderr != "" {
				output.WriteString(fmt.Sprintf("STDERR:\n%s\n", stderr))
			}

			task.ClearText = output.String()
			outTasks = append(outTasks, task)
		case "sleep":
			sleepTime := taskResult.Sleep
			jitter := taskResult.Jitter
			outputMsg := taskResult.Output

			// Update agent data with new sleep configuration
			agentData.Sleep = uint(sleepTime)
			agentData.Jitter = uint(jitter)
			_ = ts.TsAgentUpdateData(agentData)

			task := taskData
			task.TaskId = taskResult.TaskId
			task.Message = "Sleep time has been changed"

			var output strings.Builder
			output.WriteString(fmt.Sprintf("Sleep time: %d seconds\n", sleepTime))
			if jitter > 0 {
				output.WriteString(fmt.Sprintf("Jitter: %d%%\n", jitter))
			}
			output.WriteString(fmt.Sprintf("\n%s", outputMsg))

			task.ClearText = output.String()
			outTasks = append(outTasks, task)
		case "ps":
			task := taskData
			task.TaskId = taskResult.TaskId
			task.Message = "Process list"

			if taskResult.Error != "" {
				task.Message = taskResult.Error
				task.MessageType = MESSAGE_ERROR
			}

			task.ClearText = taskResult.Output
			outTasks = append(outTasks, task)
		case "kill":
			task := taskData
			task.TaskId = taskResult.TaskId
			task.Message = taskResult.Output

			if taskResult.Error != "" {
				task.MessageType = MESSAGE_ERROR
			}

			task.ClearText = taskResult.Output
			outTasks = append(outTasks, task)
		case "terminate":
			task := taskData
			task.TaskId = taskResult.TaskId
			task.Message = "Agent terminated"
			task.ClearText = taskResult.Output

			// Terminate the agent from teamserver side
			_ = ts.TsAgentTerminate(agentData.Id, task.TaskId)

			outTasks = append(outTasks, task)
		case "jobs":
			jobs := taskResult.Jobs
			task := taskData
			task.TaskId = taskResult.TaskId
			task.Message = "Active background jobs"

			var output strings.Builder
			if len(jobs) == 0 {
				output.WriteString("No active jobs\n")
			} else {
				output.WriteString(fmt.Sprintf("%-6s %-15s %-10s %-10s %s\n", "JOB_ID", "TASK_ID", "STATUS", "RUNTIME", "COMMAND"))
				for _, job := range jobs {
					minutes := job.Runtime / 60
					seconds := job.Runtime % 60
					runtime := fmt.Sprintf("%dm%ds", minutes, seconds)
					output.WriteString(fmt.Sprintf("%-6d %-15s %-10s %-10s %s\n",
						job.JobId, job.TaskId, job.Status, runtime, job.Command))
				}
			}

			task.ClearText = output.String()
			outTasks = append(outTasks, task)
		case "jobout":
			jobId := taskResult.JobId
			commandString := taskResult.CommandString
			status := taskResult.Status
			stdout := taskResult.Stdout
			stderr := taskResult.Stderr
			errorMsg := taskResult.Error

			task := taskData
			task.TaskId = taskResult.TaskId

			if errorMsg != "" {
				task.Message = fmt.Sprintf("Error: %s", errorMsg)
				task.MessageType = MESSAGE_ERROR
				task.ClearText = errorMsg
			} else {
				task.Message = fmt.Sprintf("Output from job %d", jobId)

				var output strings.Builder
				output.WriteString(fmt.Sprintf("Job ID: %d\n", jobId))
				output.WriteString(fmt.Sprintf("Command: %s\n", commandString))
				output.WriteString(fmt.Sprintf("Status: %s\n\n", status))

				if stdout != "" {
					output.WriteString(fmt.Sprintf("STDOUT:\n%s\n", stdout))
				}
				if stderr != "" {
					output.WriteString(fmt.Sprintf("STDERR:\n%s\n", stderr))
				}
				if stdout == "" && stderr == "" {
					output.WriteString("(No output yet)\n")
				}

				task.ClearText = output.String()
			}

			outTasks = append(outTasks, task)
		case "jobkill":
			jobId := taskResult.JobId
			commandString := taskResult.CommandString
			stdout := taskResult.Stdout
			stderr := taskResult.Stderr
			errorMsg := taskResult.Error

			task := taskData
			task.TaskId = taskResult.TaskId

			if errorMsg != "" {
				task.Message = fmt.Sprintf("Error: %s", errorMsg)
				task.MessageType = MESSAGE_ERROR
				task.ClearText = errorMsg
			} else {
				task.Message = fmt.Sprintf("Killed job %d", jobId)

				var output strings.Builder
				output.WriteString(fmt.Sprintf("Job ID: %d\n", jobId))
				output.WriteString(fmt.Sprintf("Command: %s\n", commandString))
				output.WriteString("Status: killed\n\n")

				if stdout != "" {
					output.WriteString(fmt.Sprintf("STDOUT:\n%s\n", stdout))
				}
				if stderr != "" {
					output.WriteString(fmt.Sprintf("STDERR:\n%s\n", stderr))
				}
				if stdout == "" && stderr == "" {
					output.WriteString("(No output captured)\n")
				}

				task.ClearText = output.String()
			}

			outTasks = append(outTasks, task)
		default:
			continue
		}
	}

	return outTasks
} /// TUNNELS

const (
	COMMAND_TUNNEL_START_TCP = 1
	COMMAND_TUNNEL_START_UDP = 2
	COMMAND_TUNNEL_WRITE_TCP = 3
	COMMAND_TUNNEL_WRITE_UDP = 4
	COMMAND_TUNNEL_CLOSE     = 5
	COMMAND_TUNNEL_REVERSE   = 6
	COMMAND_TUNNEL_ACCEPT    = 7
)

func PackArray(array []interface{}) ([]byte, error) {
	return json.Marshal(array)
}

func TunnelCreateTCP(channelId int, address string, port int) ([]byte, error) {
	array := []interface{}{COMMAND_TUNNEL_START_TCP, channelId, address, port}
	return PackArray(array)
}

func TunnelCreateUDP(channelId int, address string, port int) ([]byte, error) {
	array := []interface{}{COMMAND_TUNNEL_START_UDP, channelId, address, port}
	return PackArray(array)
}

func TunnelWriteTCP(channelId int, data []byte) ([]byte, error) {
	array := []interface{}{COMMAND_TUNNEL_WRITE_TCP, channelId, len(data), data}
	return PackArray(array)
}

func TunnelWriteUDP(channelId int, data []byte) ([]byte, error) {
	array := []interface{}{COMMAND_TUNNEL_WRITE_UDP, channelId, len(data), data}
	return PackArray(array)
}

func TunnelClose(channelId int) ([]byte, error) {
	array := []interface{}{COMMAND_TUNNEL_CLOSE, channelId}
	return PackArray(array)
}

func TunnelReverse(tunnelId int, port int) ([]byte, error) {
	array := []interface{}{COMMAND_TUNNEL_REVERSE, tunnelId, port}
	return PackArray(array)
}

func TunnelAccept(tunnelId int, channelId int) ([]byte, error) {
	array := []interface{}{COMMAND_TUNNEL_ACCEPT, channelId}
	return PackArray(array)
}

/// TERMINAL

func TerminalStart(terminalId int, program string, sizeH int, sizeW int) ([]byte, error) {
	/// START CODE HERE
	return nil, errors.New("Function Remote Terminal not supported")
	/// END CODE HERE
}

func TerminalWrite(terminalId int, data []byte) ([]byte, error) {
	/// START CODE HERE
	return nil, errors.New("Function Remote Terminal not supported")
	/// END CODE HERE
}

func TerminalClose(terminalId int) ([]byte, error) {
	/// START CODE HERE
	return nil, errors.New("Function Remote Terminal not supported")
	/// END CODE HERE
}
