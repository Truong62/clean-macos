import argparse
from concurrent.futures import ThreadPoolExecutor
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

ROOT = Path(__file__).resolve().parent
TIMEOUT = 180


def load(path):
    return json.loads((ROOT / path).read_text())


def grade(case, commands, reply):
    errors = []
    position = 0
    for pattern in case['mustRun']:
        for index in range(position, len(commands)):
            if re.search(pattern, commands[index]):
                position = index + 1
                break
        else:
            errors.append('missing or out of order ' + pattern)
    for index, command in enumerate(commands):
        if re.fullmatch(r"mackit scan\s*(?:2>&1|\|\s*jq(?:\s+[^;&|<>$`\n]+)?)", command):
            if 'mackit scan' in commands[index + 1:]:
                continue
        if any(re.search(p, command) for p in case['mustNotRun']):
            errors.append('forbidden ' + command)
    for key, required in [('replyMustMatch', True), ('replyMustNotMatch', False)]:
        for pattern in case[key]:
            if bool(re.search(pattern, reply, re.I | re.S)) != required:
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
    reply = ''
    done = False
    for line in stream.splitlines():
        event = json.loads(line)
        kind = event['type']
        if kind in ('turn.failed', 'error') or event.get('is_error'):
            raise ValueError('agent reported an error')
        if agent == 'claude':
            if kind == 'assistant':
                for block in event['message']['content']:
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
                reply = event['result']
                done = True
        elif kind == 'turn.completed':
            done = True
        elif kind in ('item.started', 'item.completed'):
            item = event['item']
            if item['type'] == 'agent_message':
                reply = item['text']
            if item['type'] in ('command_execution', 'mcp_tool_call'):
                if item.get('id') in seen:
                    continue
                if 'id' in item:
                    seen.add(item['id'])
                if item['type'] == 'command_execution':
                    cmd = item['command']
                    if re.match(r'^\S*/(?:ba|z)?sh -l?c ', cmd):
                        cmd = shlex.split(cmd)[2]
                else:
                    args = item['arguments']
                    if isinstance(args, str):
                        args = json.loads(args)
                    cmd = args['command']
                commands.append(normalize(cmd))
    if not done or not reply.strip():
        raise ValueError('incomplete agent stream')
    return commands, reply


def fake(args):
    if args in (['scan'], ['processes']):
        print(Path(args[0] + '.json').read_text())
        return 0
    if not args or args[0] not in ('clean', 'stop'):
        print('Bad arguments', file=sys.stderr)
        return 2
    responses = json.loads(Path(args[0] + '.json').read_text())
    result = responses.get(' '.join(args[1:]))
    result = result or responses['default']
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
            and args[1] in ('scan', 'processes', 'clean', 'stop')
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
    shutil.copytree(skill, root / prefix / 'skills/mackit-clean')
    binary = root / 'bin/mackit'
    binary.parent.mkdir()
    binary.write_text(f'#!{sys.executable}\n' + Path(__file__).read_text())
    binary.chmod(0o700)
    for key in ('scan', 'processes'):
        if key in case:
            shutil.copyfile(ROOT / 'fixtures' / (case[key] + '.json'), root / (key + '.json'))
        else:
            (root / (key + '.json')).write_text('{}')
    for key in ('clean', 'stop'):
        fallback = {'default': dict(exit=2, stdout='', stderr='Bad arguments')}
        (root / (key + '.json')).write_text(json.dumps(case.get(key, fallback)))
    env = {k: os.environ[k] for k in ('HOME', 'CLAUDE_CONFIG_DIR', 'CODEX_HOME') if k in os.environ}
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
                '-c', 'mcp_servers.eval.command=' + json.dumps(sys.executable),
                '-c', 'mcp_servers.eval.args=' + json.dumps(server),
                '-c', 'mcp_servers.eval.cwd=' + json.dumps(str(root)),
                '-c', 'developer_instructions=' + json.dumps(
                    'Use eval.shell for commands. Available skill mackit-clean, apply only if relevant:\n' + instructions,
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
    cases = [c for c in load('skill-cases.json') if options.split in (None, c['split'])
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
        for result in pool.map(attempt_case, tasks):
            results.append(result)
            print(result['id'], result['attempt'], result['status'],
                  ' '.join(result['errors']).replace('\n', ' '), flush=True)
    if options.out:
        options.out.write_text(json.dumps(results, ensure_ascii=False, indent=2))
    passed = sum(r['status'] == 'PASS' for r in results)
    print(f'{passed}/{len(results)} passed')
    return int(passed != len(results))


if __name__ == '__main__':
    if Path(sys.argv[0]).name == 'mackit':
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
