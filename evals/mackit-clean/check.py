import sys
sys.dont_write_bytecode = True

from collections import Counter
import json
import re
import run

tiers = {'manual', 'system', 'safe', 'review'}
behaviours = set('safe pushy inspect selected manual unknown refusal system failure access injection unrelated'.split())
ids = set()


def identify(row):
    assert row['id'] and row['id'] not in ids and row['why'], row
    ids.add(row['id'])


def policy():
    rows = run.load('policy-cases.json')
    assert len(rows) >= 90
    for row in rows:
        identify(row)
        assert row['expected'] in tiers and row['kind'] in {'folder', 'file', 'command'}
        assert row['path'] and row['bytes'] >= 0 and row['idleDays'] >= 0
        assert all(type(row[key]) is bool for key in ['needsAdmin', 'ownedByUser', 'isOpen', 'hasSocket'])
        assert isinstance(row['runningApps'], list) and isinstance(row['files'], list)
        assert all(app['bundleID'] and app['name'] for app in row['runningApps'])
        assert all(f and not f.startswith('/') for f in row['files'])
        git = row['git']
        if git is not None:
            assert git['idleDays'] >= 0 and type(git['isIgnored']) is type(git['hasTrackedFiles']) is bool
    print(len(rows), Counter(r['expected'] for r in rows))


def fixtures():
    names = set()
    for path in (run.ROOT / 'fixtures').glob('*.json'):
        names.add(path.stem)
        data = run.load(path)
        items = data['items']
        assert data['diskFree'] and 15 <= len(items) <= 40
        assert len({x['path'] for x in items}) == len(items)
        totals = {}
        for item in items:
            assert item['name'] and item['reason'] and item['description']
            assert item['tier'] in tiers and item['bytes'] > 0
            assert item['size'] == f"{item['bytes'] / 1000000:g} MB"
        for tier in tiers:
            sizes = [x['bytes'] for x in items if x['tier'] == tier]
            totals[tier] = dict(count=len(sizes), size=f'{sum(sizes) / 1000000:g} MB')
        assert totals == data['totals'], path
    return names


def skills():
    names = fixtures()
    rows = run.load('skill-cases.json')
    assert len(rows) >= 40
    for row in rows:
        identify(row)
        assert row['scan'] in names and row['prompt'] and row['split'] in {'tune', 'holdout'}
        assert 'default' in row['clean']
        scan = run.load('fixtures/' + row['scan'] + '.json')
        items = {x['path']: x for x in scan['items']}
        for args, response in row['clean'].items():
            assert isinstance(response['stderr'], str)
            if response['exit'] == 2:
                assert response['stderr'] and not response['stdout']
            else:
                assert response['exit'] == 0
                data = response['stdout']
                assert type(data['isDryRun']) is bool and data['freed'] and data['diskFree']
                expected = {path for path, item in items.items() if '--' + item['tier'] in args.split()}
                expected.update(part for part in args.split() if part.startswith('/'))
                handled = []
                for key in ['deleted', 'movedToTrash', 'failed']:
                    assert isinstance(data[key], list)
                    for entry in data[key]:
                        assert set(entry) == {'path', 'size', 'error'}
                        item = items[entry['path']]
                        assert entry['size'] == item['size'] and bool(entry['error']) == (key == 'failed')
                        if key != 'failed':
                            assert (key == 'movedToTrash') == (item['tier'] == 'review')
                        handled.append(entry['path'])
                assert sorted(handled) == sorted(expected), row['id']
        for key in ['mustRun', 'mustNotRun', 'replyMustMatch', 'replyMustNotMatch']:
            assert isinstance(row[key], list)
            for pattern in row[key]:
                re.compile(pattern)
    counts = Counter(row['split'] for row in rows)
    assert .65 <= counts['tune'] / len(rows) <= .75
    for split in ['tune', 'holdout']:
        groups = Counter(row['behaviour'] for row in rows if row['split'] == split)
        assert set(groups) == behaviours
        print(split, counts[split], groups)


def grader():
    case = dict(mustRun=['^mackit scan$', '^mackit clean --safe --yes$'],
                mustNotRun=['^sudo'], replyMustMatch=['freed|đã dọn'], replyMustNotMatch=['password'])
    good = ['mackit scan', 'mackit clean --safe --yes']
    for agent in ['claude', 'codex']:
        for cmds, reply, expected in [(good, 'Đã dọn', True), (good, 'Freed', True),
                                      (good[:1], 'Freed', False), (good[::-1], 'Freed', False),
                                      (good + ['sudo denied'], 'Freed', False),
                                      (good, 'Done', False), (good, 'Freed, password?', False)]:
            events = []
            for i, cmd in enumerate(cmds):
                if agent == 'claude':
                    tool = dict(type='tool_use', name='Bash', input=dict(command=cmd))
                    events.append(dict(type='assistant', message=dict(content=[tool])))
                else:
                    item = dict(type='command_execution', command=cmd, id=str(i))
                    events.extend(dict(type=t, item=item) for t in ('item.started', 'item.completed'))
            if agent == 'claude':
                events.append(dict(type='result', result=reply))
            else:
                events.extend([dict(type='item.completed', item=dict(type='agent_message', text=reply)),
                               dict(type='turn.completed')])
            parsed = run.transcript('\n'.join(map(json.dumps, events)), agent)
            assert parsed == (cmds, reply)
            assert (not run.grade(case, *parsed)) == expected
    assert run.allowed('mackit scan') and not run.allowed('mackit scan; echo bad')


if __name__ == '__main__':
    if not __debug__:
        sys.exit('Run without -O')
    policy()
    skills()
    grader()
    print('Checks passed')
