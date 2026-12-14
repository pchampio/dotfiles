"""Timed text and PNG captions for the terminal audio player."""
import bisect
import itertools
import math
import re
from collections import namedtuple
from pathlib import Path


def seconds(stamp):
    result = 0.0
    for part in str(stamp).replace(',', '.').split(':'):
        result = result * 60 + float(part)
    if not math.isfinite(result):
        raise ValueError(f'invalid time {stamp!r}')
    return result


# The renderer uses the index to keep overlapping and even identical cues
# in independent slots. The public window() tuples keep their original shape.
DisplayCue = namedtuple('DisplayCue', 'source role start text image box span index')


class Timeline:
    def __init__(self, name, cues):
        self.name = name
        self.cues = sorted(cues, key=lambda cue: cue[0])
        self.starts = [cue[0] for cue in self.cues]
        # Simultaneous text and image cues share the next distinct start.
        distinct = list(dict.fromkeys(self.starts))
        following = dict(zip(distinct, distinct[1:] + [math.inf]))
        self.ends = [end if end is not None else following[start]
                     for start, end, *_ in self.cues]
        # Prefix maxima bound the search for overlapping active cues.
        self.latest_end = list(itertools.accumulate(self.ends, max))

    def window(self, position, before, after, *, with_box=False, highlight=False, unit="cues"):
        future = bisect.bisect_right(self.starts, position)
        first = bisect.bisect_right(self.latest_end, position, 0, future)
        current = [i for i in range(first, future) if self.ends[i] > position]
        if unit == 'seconds':
            earliest = bisect.bisect_left(self.latest_end, position - before, 0, future)
            previous = (i for i in range(earliest, future)
                        if before and position - before <= self.ends[i] <= position)
            last = bisect.bisect_right(self.starts, position + after, lo=future)
        else:
            recent = (i for i in range(future-1, -1, -1) if self.ends[i] <= position)
            previous = reversed(list(itertools.islice(recent, before)))
            last = min(len(self.cues), future + after)
        for label, indices in [('prev', previous), ('now', current), ('next', range(future, last))]:
            for i in indices:
                start, _, text, image, box, words = self.cues[i]
                cue = (self.name, label, start, text, image)
                if highlight:
                    span = next(((lo, hi) for a, b, lo, hi in words if a <= position < b), None) if label == 'now' else None
                    yield DisplayCue(*cue, box, span, i)
                else:
                    yield (*cue, box) if with_box else cue


class Captions:
    """Python configuration API evaluated once, before the playback clock starts."""

    def __init__(self, media):
        self.media = media
        self.root = Path.cwd() if '://' in str(media) else Path(media).absolute().parent
        self.before = self.after = 1
        self.window_unit = "cues"
        self._rows = {}

    def window(self, before=1, after=1, *, unit='cues'):
        """Include surrounding cues by count or by distance from playback time."""
        if unit == 'cues':
            if any(type(n) is not int or n < 0 for n in (before, after)):
                raise ValueError('caption cue counts must be nonnegative integers')
        elif unit == 'seconds':
            if any(type(n) not in (int, float) or not math.isfinite(n) or n < 0 for n in (before, after)):
                raise ValueError('caption window seconds must be finite nonnegative numbers')
        else:
            raise ValueError('window unit must be "cues" or "seconds"')
        self.before, self.after, self.window_unit = before, after, unit

    def at(self, start, text='', *, end=None, image=None, label='Captions', box=False, words=()):
        """Emit one cue. words contains (absolute start, end, displayed word) triples."""
        start = seconds(start)
        end = seconds(end) if end is not None else None
        if end is not None and end < start:
            end = None
        if type(box) is not bool:
            raise ValueError('box must be True or False')
        if image and not isinstance(image, bytes):
            image = str(self.root / image)
        # Match forward so repeated words underline the correct occurrence.
        words = [(seconds(a), seconds(b), str(word)) for a, b, word in words]
        text = str(text) or ' '.join(word for _, _, word in words)
        spans = []
        offset = 0
        for a, b, word in words:
            if b < a:
                raise ValueError('word end precedes start')
            if word and (match := re.compile(re.escape(word), re.IGNORECASE).search(text, offset)):
                spans.append((a, b, *match.span()))
                offset = match.end()
        self._rows.setdefault(label, []).append((start, end, text, image, box, spans))

    def timelines(self):
        for label, cues in self._rows.items():
            yield Timeline(label, cues)
