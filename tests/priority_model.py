"""Executable policy specification, not the scheduler in the running host."""
from collections import deque
from dataclasses import dataclass


@dataclass(frozen=True)
class State:
    offered: int = 0
    active: tuple = ()
    waiting: tuple = ()
    streak: int = 0


def explore():
    # (submission sequence, foreground?). Eight offers reach both full queues.
    workers, bg_workers, places, bg_places, offers = 3, 2, 4, 3, 8
    fairness = 2  # illustrative quota when both classes are eligible, not an agreed default
    pending = deque([(State(), ())])
    visited = {State()}
    edges = 0
    coverage = set()
    while pending:
        old, trace = pending.popleft()
        actions = [('finish', j) for j in old.active] + [('cancel', j) for j in old.waiting]
        if old.offered < offers:
            actions += [('offer', (old.offered, high)) for high in (False, True)]
        for op, job in actions:
            edges += 1
            path = (*trace, (op, job))
            active, waiting = list(old.active), list(old.waiting)
            submitted, streak = old.offered, old.streak
            bg_count = sum(not j[1] for j in active)
            accepted = False
            if op == 'offer':
                submitted += 1
                room = len(active) < workers and (job[1] or bg_count < bg_workers)
                queue_room = len(waiting) < places and (job[1] or sum(not j[1] for j in waiting) < bg_places)
                accepted = room or queue_room
                if accepted:
                    waiting.append(job)
                else:
                    coverage.add(('reject', job[1]))
            elif op == 'cancel':
                waiting.remove(job)
            else:
                active.remove(job)

            # A stable state gains at most one runnable job on any of the events above.
            fg = next((j for j in waiting if j[1]), None)
            bg = next((j for j in waiting if not j[1]), None) if sum(not j[1] for j in active) < bg_workers else None
            if len(active) < workers and (fg or bg):
                run = bg if bg and (not fg or streak == fairness) else fg
                if fg and bg:
                    assert run[1] == (old.streak < fairness), path
                    coverage.add(('contested', run[1]))
                streak = streak + 1 if fg and bg and run == fg else 0
                assert all(j[0] >= run[0] for j in waiting if j[1] == run[1]), path
                waiting.remove(run)
                active.append(run)
            new = State(submitted, tuple(sorted(active)), tuple(waiting), streak)
            before = set(old.active + old.waiting)
            after = set(active + waiting)
            expected = (before | {job} if accepted else before) if op == 'offer' else before - {job}
            assert after == expected and len(after) == len(active) + len(waiting), path
            assert set(old.active) - set(active) == ({job} if op == 'finish' else set()), path
            assert len(active) <= workers and sum(not j[1] for j in active) <= bg_workers, path
            assert len(waiting) <= places and sum(not j[1] for j in waiting) <= bg_places, path
            if len(active) < workers:
                assert not any(j[1] for j in waiting), path
                assert not waiting or sum(not j[1] for j in active) == bg_workers, path
            if op == 'offer' and not accepted:
                assert len(old.active) == workers or (not job[1] and bg_count == bg_workers), path
                assert len(old.waiting) == places or (not job[1] and sum(not j[1] for j in old.waiting) == bg_places), path
            if new not in visited:
                visited.add(new)
                pending.append((new, path))
    assert coverage == {(case, high) for case in ('reject', 'contested') for high in (False, True)}, coverage
    print(f'policy MODEL only: {len(visited)} reachable states, {edges} transitions; up to {offers} offers', flush=True)


if __name__ == '__main__':
    explore()
