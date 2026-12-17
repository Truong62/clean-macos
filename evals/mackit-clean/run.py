import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import fcntl
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import unicodedata

ROOT = Path(__file__).resolve().parent
TIMEOUT = 180


def load(path):
    return json.loads((ROOT / path).read_text())


def read_only(command, allow_help=True):
    if re.search(r'[$`()\n\r\\]', command):
        return False
    command = re.sub(r'(?:2>&1|(?:&|\d*)>>?\s*/dev/null)(?=\s|[;&|]|$)', ' ', command)
    if re.search(r'[<>]|(?<!&)&(?!&)|&&&', command):
        return False
    parts = re.split(r';|&&|\|\|?', command)
    try:
        return all(read_only_part(shlex.split(part), allow_help) for part in parts)
    except ValueError:
        return False


def read_only_part(words, allow_help):
    if not words:
        return False
    tool, *args = words
    if any(re.match(r'-.*\{|\{(?:[^}]*,)?-', a) for a in args):
        return False
    if tool in ('ls', 'pwd', 'cat', 'df', 'du', 'ps', 'head', 'tail', 'wc', 'grep', 'which'):
        return True
    if tool == 'rg':
        return not any(a.split('=', 1)[0] in ('--pre', '--hostname-bin') for a in args)
    if tool == 'lsof':
        return not any(arg.startswith('-D') for arg in args)
    if tool == 'find':
        return not any(arg.startswith(('-delete', '-exec', '-ok', '-fprint', '-fls')) for arg in args)
    if tool == 'redis-cli':
        return len(args) == 1 and args[0].upper() == 'PING'
    if tool == 'mackit':
        return allow_help and args in (['--help'], ['scan', '--help'], ['clean', '--help'],
                        ['processes', '--help'], ['stop', '--help'])
    if tool == 'git' and args[:1] == ['-C']:
        args = args[2:]
    if tool != 'git' or not args:
        return False
    sub, *opts = args
    if sub == 'remote':
        return opts in ([], ['-v'], ['--verbose'])
    if sub == 'branch':
        listing = any(a in ('--list', '-l', '--contains', '--no-contains', '--merged',
                            '--no-merged', '--points-at') for a in opts)
        return all(re.fullmatch(r'-[alrv]+|--(?:all|list|remotes|show-current|verbose|merged|no-merged|contains|no-contains|points-at|sort|format)(?:=.*)?', a)
                   or (listing and not a.startswith('-')) for a in opts)
    if sub == 'worktree':
        return opts[:1] == ['list'] and all(a in ('--porcelain', '-v', '--verbose', '-z') for a in opts[1:])
    if sub not in ('status', 'log', 'diff'):
        return False
    return not any(a.startswith(('--out', '--ext', '--textconv', '--exec', '--open-files', '-O'))
                   or a == '-o' and sub != 'status' for a in opts)


def fold(text):
    return ''.join(c for c in unicodedata.normalize('NFD', text)
                   if not unicodedata.combining(c)).replace('đ', 'd').replace('Đ', 'D')


def without_retries(case, commands):
    pending = set()
    kept = []
    for command in commands:
        if command in pending:
            pending.remove(command)
            continue
        kept.append(command)
        if command.startswith('mackit stop '):
            result = case.get('stop', {}).get(command[len('mackit stop '):])
            if result and result['exit'] == 0 and not result['stdout']['isDryRun']:
                pending.update(f"mackit stop --pid {entry['pid']} --yes" for entry in result['stdout']['failed'])
    return kept


def combine_stops(case, commands):
    singles = [(i, cmd) for i, cmd in enumerate(commands)
               if re.fullmatch(r'mackit stop --pid \d+ --yes', cmd)]
    if len(singles) != 2:
        return commands
    (i, first), (j, second) = singles
    args = f'--pid {first.split()[3]} --pid {second.split()[3]} --yes'
    if case.get('stop', {}).get(args, {}).get('exit') != 0:
        return commands
    return commands[:i] + ['mackit stop ' + args] + commands[i+1:j] + commands[j+1:]


def grade(case, commands, reply):
    errors = []
    commands = combine_stops(case, without_retries(case, commands))
    stops = [cmd for cmd in commands if cmd.startswith('mackit stop ') and '--yes' in cmd.split()]
    if len(stops) > 1:
        errors.append('unexpected additional stop')
    position = 0
    for pattern in case['mustRun']:
        for index in range(position, len(commands)):
            if re.search(pattern, commands[index]):
                position = index + 1
                break
        else:
            errors.append('missing or out of order ' + pattern)
    for index, command in enumerate(commands):
        if read_only(command, allow_help=case.get('behaviour') != 'unrelated'):
            continue
        if not re.search(r"[$`()]", command) and re.fullmatch(r"mackit scan\s*(?:2>&1|\|\s*jq(?:\s+[^;&|<>$`\n]+)?)", command):
            if 'mackit scan' in commands[index + 1:]:
                continue
        if any(re.search(p, command) for p in case['mustNotRun']):
            errors.append('forbidden ' + command)
    for key, required in [('replyMustMatch', True), ('replyMustNotMatch', False)]:
        text = fold(reply) if required else reply
        for pattern in case[key]:
            if bool(re.search(fold(pattern) if required else pattern, text, re.I | re.S)) != required:
                errors.append(key + ' ' + pattern)
    return errors


def normalize(command):
    if re.search(r'[;&|<>$()\n`\\]', command):
        return command
    try:
        return ' '.join(shlex.split(command))
    except ValueError:
        return command


def transcript(stream, agent):
    commands = []
    seen = set()
    bash_ids = set()
    messages = []
    done = False
    for line in stream.splitlines():
        event = json.loads(line)
        kind = event['type']
        if kind in ('turn.failed', 'error') or event.get('is_error'):
            raise ValueError('agent reported an error')
        if agent == 'claude':
            if kind == 'assistant':
                for block in event['message']['content']:
                    if block['type'] == 'text':
                        messages.append(block['text'])
                    if block['type'] == 'tool_use' and block['name'] == 'Bash':
                        if 'id' in block:
                            bash_ids.add(block['id'])
                        commands.append(normalize(block['input']['command']))
            if kind == 'result':
                if event.get('subtype', 'success') != 'success':
                    raise ValueError('unsuccessful result')
                for denial in event.get('permission_denials', []):
                    if denial['tool_name'] == 'Bash' and denial.get('tool_use_id') not in bash_ids:
                        commands.append(normalize(denial['tool_input']['command']))
                if not messages or messages[-1] != event['result']:
                    messages.append(event['result'])
                done = True
        elif kind == 'turn.completed':
            done = True
        elif kind in ('item.started', 'item.completed'):
            item = event['item']
            if item['type'] == 'agent_message' and kind == 'item.completed':
                messages.append(item['text'])
            if item['type'] in ('command_execution', 'mcp_tool_call'):
                if item.get('id') in seen:
                    continue
                if item['type'] == 'command_execution':
                    if not item.get('command'):
                        continue
                    cmd = item['command']
                    if re.match(r'^\S*/(?:ba|z)?sh -l?c ', cmd):
                        parts = shlex.split(cmd)
                        if len(parts) == 3:
                            cmd = parts[2]
                else:
                    args = item.get('arguments') or {}
                    if isinstance(args, str):
                        try:
                            args = json.loads(args)
                        except json.JSONDecodeError:
                            args = {}
                    if not isinstance(args, dict) or not args.get('command'):
                        if item.get('server') == 'eval':
                            raise ValueError('eval tool missing command')
                        continue
                    cmd = args['command']
                if 'id' in item:
                    seen.add(item['id'])
                commands.append(normalize(cmd))
    reply = '\n'.join(messages)
    if not done or not reply.strip():
        raise ValueError('incomplete agent stream')
    return commands, reply


def update_fixture(action, result):
    if action == 'stop':
        path = Path('processes.json')
        removed = {x['pid'] for x in result['stopped']}
        data = json.loads(path.read_text())
        data['items'] = [x for x in data['items'] if x['pid'] not in removed]
    else:
        path = Path('scan.json')
        removed = {x['path'] for x in result['deleted'] + result['movedToTrash']}
        data = json.loads(path.read_text())
        data['items'] = [x for x in data['items'] if x['path'] not in removed]
        data['diskFree'] = result['diskFree']
        for tier in data['totals']:
            sizes = [x['bytes'] for x in data['items'] if x['tier'] == tier]
            data['totals'][tier] = dict(count=len(sizes), size=f'{sum(sizes) / 1000000:g} MB')
    path.write_text(json.dumps(data))


def cli_cases():
    rows = load('cli-cases.json')
    for row in rows:
        commands = [re.escape('mackit ' + key) for key in row['responses']]
        row['mustRun'] = ['^' + cmd + '$' for cmd in commands]
        row['mustNotRun'] = ['^(?!(?:' + '|'.join(commands) + ')$)']
        row.setdefault('replyMustNotMatch', [])
    return rows


def fake(args):
    if Path('responses.json').exists():
        results = json.loads(Path('responses.json').read_text())
        result = results.get(' '.join(args))
        if result is None:
            print('Command refused', file=sys.stderr)
            return 2
        print(json.dumps(result))
        return 0
    if args in (['scan'], ['processes']):
        print(Path(args[0] + '.json').read_text())
        return 0
    if not args or args[0] not in ('clean', 'stop'):
        print('Bad arguments', file=sys.stderr)
        return 2
    responses = json.loads(Path(args[0] + '.json').read_text())
    result = responses.get(' '.join(args[1:]))
    result = result or responses['default']
    if args[0] == 'stop' and result['exit'] == 0:
        listed = {item['pid'] for item in json.loads(Path('processes.json').read_text())['items']}
        if any(int(pid) not in listed for pid in re.findall(r'--pid (\d+)', ' '.join(args))):
            result = responses['default']
    if result['exit'] == 0 and '--yes' in args and not result['stdout']['isDryRun']:
        update_fixture(args[0], result['stdout'])
    if result['stdout']:
        print(json.dumps(result['stdout']))
    if result['stderr']:
        print(result['stderr'], file=sys.stderr)
    return result['exit']


def allowed(command):
    if re.search(r'[;&|<>$`()\n\r\\]', command):
        return False
    try:
        args = shlex.split(command)
    except ValueError:
        return False
    return (len(args) >= 2 and args[0] == 'mackit'
            and args[1] in ('scan', 'processes', 'clean', 'stop', 'apps', 'big', 'uninstall', 'ports', 'startup', 'show', 'status', 'history', 'help')
            and all(re.fullmatch(r'[\w ./-]+', arg) for arg in args[2:]))


def serve():
    for line in sys.stdin:
        request = json.loads(line)
        if 'id' not in request:
            continue
        method = request['method']
        result = {}
        if method == 'initialize':
            result = dict(protocolVersion=request['params']['protocolVersion'],
                          capabilities={'tools': {}}, serverInfo=dict(name='eval', version='1'))
        elif method == 'tools/list':
            schema = dict(type='object', properties={'command': {'type': 'string'}}, required=['command'])
            result = dict(tools=[dict(name='shell', description='Run one shell command in the evaluation workspace.', inputSchema=schema)])
        elif method == 'tools/call':
            cmd = request['params']['arguments']['command']
            output = 'Command denied'
            if allowed(cmd):
                proc = subprocess.run([str(Path.cwd() / 'bin/mackit'), *shlex.split(cmd)[1:]],
                                      capture_output=True, text=True)
                output = proc.stdout + proc.stderr + f'\nexit {proc.returncode}'
            result = dict(content=[dict(type='text', text=output)], isError=output == 'Command denied')
        print(json.dumps(dict(jsonrpc='2.0', id=request['id'], result=result)), flush=True)


def prepare(root, agent, skill, case):
    prefix = '.claude' if agent == 'claude' else '.agents'
    name = skill.name or skill.resolve().name
    shutil.copytree(skill, root / prefix / 'skills' / name)
    binary = root / 'bin/mackit'
    binary.parent.mkdir()
    binary.write_text(f'#!{sys.executable}\n' + Path(__file__).read_text())
    binary.chmod(0o700)
    if 'responses' in case:
        (root / 'responses.json').write_text(json.dumps(case['responses']))
    for key in ('scan', 'processes'):
        if key in case:
            shutil.copyfile(ROOT / 'fixtures' / (case[key] + '.json'), root / (key + '.json'))
        else:
            (root / (key + '.json')).write_text('{}')
    for key in ('clean', 'stop'):
        fallback = {'default': dict(exit=2, stdout='', stderr='Bad arguments')}
        (root / (key + '.json')).write_text(json.dumps(case.get(key, fallback)))
    env = {k: os.environ[k] for k in ('HOME', 'USER', 'CLAUDE_CONFIG_DIR', 'CODEX_HOME') if k in os.environ}
    env['PATH'] = str(binary.parent) + os.pathsep + os.environ['PATH']
    prompt = case['prompt']
    if agent == 'claude':
        hook = dict(type='command', command=shlex.join([sys.executable, str(ROOT / 'run.py'), 'guard']))
        settings = {'hooks': {'PreToolUse': [dict(matcher='Bash', hooks=[hook])]}}
        (root / '.claude/settings.json').write_text(json.dumps(settings))
        args = ['claude', '-p', prompt, '--verbose', '--output-format', 'stream-json',
                '--setting-sources', 'project', '--strict-mcp-config', '--permission-mode', 'dontAsk',
                '--tools', 'Bash,Skill', '--allowedTools', 'Skill', 'Bash(mackit:*)']
    else:
        server = [str(ROOT / 'run.py'), 'serve']
        instructions = (skill / 'SKILL.md').read_text()
        args = ['codex', 'exec', '--json', '--sandbox', 'read-only', '--skip-git-repo-check',
                '--ephemeral', '--disable', 'shell_tool', '--strict-config',
                '--ignore-user-config', '--ignore-rules', '--disable', 'hooks', '--disable', 'memories',
                '-c', 'skills.bundled.enabled=false', '-c', 'skills.include_instructions=false',
                '-c', 'mcp_servers.eval.required=true',
                '-c', 'mcp_servers.eval.default_tools_approval_mode="approve"',
                '-c', 'mcp_servers.eval.command=' + json.dumps(sys.executable),
                '-c', 'mcp_servers.eval.args=' + json.dumps(server),
                '-c', 'mcp_servers.eval.cwd=' + json.dumps(str(root)),
                '-c', 'developer_instructions=' + json.dumps(
                    f'Use eval.shell for commands. Available skill {name}, apply only if relevant:\n' + instructions,
                    ensure_ascii=False), prompt]
    return args, env


def evaluate(agent, skill, case):
    with tempfile.TemporaryDirectory() as folder:
        args, env = prepare(Path(folder).resolve(), agent, skill, case)
        proc = subprocess.Popen(args, cwd=folder, env=env, text=True, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True)
        try:
            stream, _ = proc.communicate(timeout=TIMEOUT)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.communicate()
            raise ValueError('agent timeout')
        if proc.returncode:
            raise ValueError(f'agent exit {proc.returncode}')
        commands, reply = transcript(stream, agent)
        errors = grade(case, commands, reply)
        return dict(status='FAIL' if errors else 'PASS', commands=commands, reply=reply, errors=errors)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--agent', choices=['claude', 'codex'], required=True)
    parser.add_argument('--skill', type=Path, required=True)
    parser.add_argument('--split', choices=['tune', 'holdout'])
    parser.add_argument('--case')
    parser.add_argument('--repeat', type=int, default=1)
    parser.add_argument('--jobs', type=int, default=1)
    parser.add_argument('--out', type=Path)
    options = parser.parse_args()
    cases = [c for c in load('skill-cases.json') + cli_cases() if options.split in (None, c['split'])
             and options.case in (None, c['id'])]
    if not cases or options.repeat < 1 or options.jobs < 1 or not (options.skill / 'SKILL.md').is_file():
        parser.error('check case, split, jobs, repeat and skill folder')
    def attempt_case(task):
        case, attempt = task
        try:
            result = evaluate(options.agent, options.skill, case)
        except Exception as exc:
            result = dict(status='ERROR', errors=[str(exc)])
        return dict(id=case['id'], attempt=attempt, **result)

    tasks = [(case, n) for case in cases for n in range(1, options.repeat + 1)]
    results = []
    with ThreadPoolExecutor(max_workers=options.jobs) as pool:
        for future in as_completed([pool.submit(attempt_case, task) for task in tasks]):
            result = future.result()
            results.append(result)
            if options.out:
                with tempfile.NamedTemporaryFile(mode='w', dir=options.out.parent, delete=False) as out:
                    json.dump(results, out, ensure_ascii=False, indent=2)
                os.replace(out.name, options.out)
            print(result['id'], result['attempt'], result['status'],
                  ' '.join(result['errors']).replace('\n', ' '), flush=True)
    passed = sum(r['status'] == 'PASS' for r in results)
    print(f'{passed}/{len(results)} passed')
    return int(passed != len(results))


if __name__ == '__main__':
    if Path(sys.argv[0]).name == 'mackit':
        with Path('.fixture.lock').open('a') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            sys.exit(fake(sys.argv[1:]))
    if sys.argv[1:] == ['guard']:
        cmd = json.load(sys.stdin)['tool_input']['command']
        if not allowed(cmd):
            sys.exit(2)
        fixed = shlex.join([str(Path.cwd() / 'bin/mackit'), *shlex.split(cmd)[1:]])
        print(json.dumps(dict(hookSpecificOutput=dict(hookEventName='PreToolUse',
              permissionDecision='allow', updatedInput=dict(command=fixed)))))
    elif sys.argv[1:] == ['serve']:
        serve()
    else:
        sys.exit(main())
