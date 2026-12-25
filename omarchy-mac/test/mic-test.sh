#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/base-test.sh"
python3 - "$ROOT" <<'PY'
import copy
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
from unittest import mock
root = Path(sys.argv[1])
sys.dont_write_bytecode = True
loader = importlib.machinery.SourceFileLoader('mic', str(root / 'bin/omarchy-audio-asahi-mic-map'))
spec = importlib.util.spec_from_loader(loader.name, loader)
m = importlib.util.module_from_spec(spec); loader.exec_module(m)
# The host's model and sound cards stay out of it.
m.MODEL = Path('/nonexistent/model'); m.ASOUND_CARDS = Path('/nonexistent/cards'); m.WIREPLUMBER_CONF = Path('/nonexistent/conf.d')
DSP = 'effect_output.j414-mic'
EXISTING = 'module-remap-source', 'source_name=omarchy_asahi_mic master=' + DSP + ' channels=2 source_properties=' + m.OWNER + '=existing'
# The virtual source 0.1.2 mapped into, under the same name.
VIRTUAL_MODULE = dict(index='39', name='module-null-sink', argument='media.class=Audio/Source/Virtual sink_name=omarchy_asahi_mic channels=2 sink_properties=' + m.OWNER + '=virtual')
LEGACY_MODULE = dict(index='41', name='module-null-sink', argument='sink_name=omarchy_asahi_mic channels=2 sink_properties=device.description=AsahiMicrophone ' + m.OWNER + '=old')
def obj(name, value=27525, mute=True):
    return dict(name=name, volume={'front-left': {'value': value}, 'front-right': {'value': value}}, mute=mute)
class Audio:
    def __init__(self, existing=False, default=DSP):
        self.calls = []; self.default = default; self.existing = existing
        self.mapping = obj(m.MAPPING)
        self.module = dict(index='40', name=EXISTING[0], argument=EXISTING[1]) if existing else None
        self.legacy = None
        self.linked = {}; self.missing = None; self.fail_link = None; self.fail_module = False
        self.fail_query = False; self.fail_graph = False; self.concurrent = False
        self.next_id = 100; self.auto_input = False; self.initial_input = default; self.no_dsp = False
        self.carries_signal = True; self.probes = []; self.probe_choice = None
        self.notices = []; self.feeds = {m.MAPPING}; self.routes = 0; self.route_choice = None
        self.stamp = None; self.restarts = 0; self.link_error = 'link rejected after partial creation'
        self.cards = [dict(name='alsa_card.platform-sound', active_profile='HiFi')]
        self.dsp_ports = ['capture_AUX0']; self.capture_ports = ['input_FL', 'input_FR']; self.has_array = True
        # WirePlumber links the DSP's mono port to the remap source's left side
        # this many graph queries after the module loads (None: never).
        self.wireplumber_links = None; self.loaded_at = None; self.queries = 0
    def restart_session_manager(self, reason): self.restarts += 1; return 0
    def array(self): return self.has_array
    def updating(self): return getattr(self, 'busy', False)
    def objects(self, kind):
        if self.fail_query: raise RuntimeError('live Pulse query failed')
        if kind == 'sources':
            legacy = [copy.deepcopy(self.legacy[1])] if self.legacy else []
            return ([] if self.no_dsp else [obj(DSP, 45875, False)]) + [obj('usb-mic')] + ([copy.deepcopy(self.mapping)] if self.existing else []) + legacy
        if kind == 'sinks': return [obj('speakers')] + ([copy.deepcopy(self.legacy[0])] if self.legacy else [])
        if kind == 'cards': return copy.deepcopy(self.cards)
        raise AssertionError(kind)
    def modules(self):
        return [module for module in (self.module, LEGACY_MODULE if self.legacy else None) if module]
    def graph(self):
        if self.fail_graph: raise RuntimeError('live graph query failed')
        self.queries += 1
        if (self.existing and self.wireplumber_links is not None and self.loaded_at is not None
                and self.queries - self.loaded_at >= self.wireplumber_links and not any(input_ == 21 for input_, _ in self.linked.values())):
            self.next_id += 1; self.linked[self.next_id] = (21, None)
        nodes = [dict(id=1, type='PipeWire:Interface:Node', info={'props': {'node.name': DSP}})]
        ports = [(11 + index, 1, name) for index, name in enumerate(self.dsp_ports)]
        if self.existing:
            nodes.append(dict(id=2, type='PipeWire:Interface:Node', info={'props': {'node.name': m.MAPPING}}))
            nodes.append(dict(id=3, type='PipeWire:Interface:Node', info={'props': {'node.name': m.CAPTURE}}))
            ports += [(21 + index, 3, name) for index, name in enumerate(self.capture_ports)] + [(23, 2, 'capture_FL'), (24, 2, 'capture_FR')]
        for id_, node, name in ports:
            if name != self.missing: nodes.append(dict(id=id_, type='PipeWire:Interface:Port', info={'props': {'node.id': node, 'port.name': name}}))
        for id_, (input_, owner) in self.linked.items():
            nodes.append(dict(id=id_, type='PipeWire:Interface:Link', info={'output-port-id': 11, 'input-port-id': input_, 'state': 'paused', 'props': {m.OWNER: owner} if owner else {}}))
        if self.concurrent and len(self.linked) == 2: self.default = 'usb-mic'
        return nodes
    def pause(self): pass
    def notify(self, *args): self.notices.append(args)
    def lid_closed(self): return getattr(self, 'lid', False)
    def signal(self, source):
        self.probes.append(source)
        if self.probe_choice is not None: self.default = self.probe_choice
        return self.carries_signal
    def route(self):
        self.routes += 1
        if self.route_choice is not None: self.default = self.route_choice
        return self.feeds
    def run(self, *args):
        self.calls.append(args)
        if args[0] == 'pw-link':
            if args[1] == '-d': self.linked.pop(int(args[2])); return ''
            input_ = int(args[-1])
            if any(other == input_ for other, _ in self.linked.values()):
                raise RuntimeError('pw-link -L: failed to link ports: File exists')
            self.next_id += 1
            self.linked[self.next_id] = (input_, json.loads(args[4])[m.OWNER])
            if self.fail_link == input_: raise RuntimeError(self.link_error)
            return ''
        assert args[0] == 'pactl', args
        command = args[1]
        if command == 'get-default-source': return self.default
        if command == 'load-module':
            if self.fail_module: raise RuntimeError('module failed')
            self.module = dict(index='42', name='module-remap-source', argument=' '.join(args[3:]))
            assert args[2] == 'module-remap-source' and 'master=' + DSP in args[3:] and 'channel_map=front-left,front-right' in args[3:], args
            self.existing = True; self.loaded_at = self.queries
            if self.auto_input: self.default = m.MAPPING
            self.mapping = obj(m.MAPPING, 65536, False)
            return '42'
        if command == 'unload-module':
            if self.legacy and args[2] == LEGACY_MODULE['index']:
                self.legacy = None
                if self.default == m.LEGACY: self.default = 'headphones.monitor'
                return ''
            self.existing = False; self.module = None; self.linked = {}
            if self.default == m.MAPPING: self.default = self.initial_input
            return ''
        if command == 'set-default-source': self.default = args[2]; return ''
        assert args[2] == m.MAPPING, 'DSP/user device must never be modified'
        if command == 'set-source-volume':
            self.mapping['volume'] = {str(i): {'value': int(value)} for i, value in enumerate(args[3:])}; return ''
        if command == 'set-source-mute': self.mapping['mute'] = args[3] == '1'; return ''
        raise AssertionError(args)
with tempfile.TemporaryDirectory() as temporary:
    directory = Path(temporary)
    def state():
        path = directory / ('state-' + str(len(list(directory.iterdir()))) + '.json'); return path
    # Numeric IDs may be recycled while the transaction is running. Old links
    # alone are not proof that the named DSP and stereo ports still own them.
    for missing in ('capture_AUX0', 'input_FL', 'input_FR'):
        class RecreatedAudio(Audio):
            def graph(self):
                graph = super().graph()
                if len(self.linked) == 2:
                    for item in graph:
                        props = item.get('info', {}).get('props', {})
                        if props.get('port.name') == missing:
                            props['port.name'] = 'unrelated-recycled-port'
                return graph
        audio = RecreatedAudio()
        try:
            m.reconcile(audio, state())
        except RuntimeError as error:
            assert 'endpoints changed' in str(error)
        else:
            raise AssertionError('recycled endpoint IDs accepted')
        assert audio.default == DSP and not audio.existing and not audio.linked
        assert ('pactl', 'set-default-source', m.MAPPING) not in audio.calls
    # A choice made during the final graph query must be observed.
    class FinalQueryChoice(Audio):
        def __init__(self):
            super().__init__()
            self.choice_injected = False
        def graph(self):
            graph = super().graph()
            if self.probes:
                self.default = 'usb-mic'
                self.choice_injected = True
            return graph
    audio = FinalQueryChoice()
    m.reconcile(audio, state())
    assert audio.choice_injected and audio.default == 'usb-mic'
    assert ('pactl', 'set-default-source', m.MAPPING) not in audio.calls
    for selected in (DSP, 'usb-mic', m.MAPPING):
        audio = Audio(True, selected); audio.linked = {90: (21, 'existing'), 91: (22, 'existing')}
        if selected == DSP:
            audio.mapping = obj(m.MAPPING, 27525, False)
        before = copy.deepcopy(audio.mapping); saved = state()
        m.reconcile(audio, saved); m.reconcile(audio, saved)
        assert audio.mapping == before, '42 percent and mute must survive repeat mapping'
        assert not any('volume' in call[1] or 'mute' in call[1] for call in audio.calls)
        assert audio.default == (m.MAPPING if selected == DSP else selected)
        assert sum(call[1] == 'set-default-source' for call in audio.calls) == (1 if selected == DSP else 0)
    # An existing muted mapping never steals the default away from the DSP (#316).
    audio = Audio(True, DSP); audio.linked = {90: (21, 'existing'), 91: (22, 'existing')}
    before = copy.deepcopy(audio.mapping); saved = state()
    m.reconcile(audio, saved); m.reconcile(audio, saved)
    assert audio.mapping == before and audio.default == DSP
    assert not any(call[1] == 'set-default-source' for call in audio.calls)
    # A mapping that carries only digital silence (#505) never becomes the
    # default input, and a default already left on it returns to the DSP.
    # The mapping itself stays, so events do not rebuild it.
    for selected in (DSP, ''):
        audio = Audio(default=selected); audio.carries_signal = False
        try: m.reconcile(audio, state())
        except RuntimeError as error: assert 'no signal' in str(error), error
        else: raise AssertionError('a silent mapping must be reported')
        assert audio.default == selected and audio.probes == [m.MAPPING]
        assert audio.existing and len(audio.linked) == 2, 'a silent mapping must not be rolled back'
    def mapped(default, signal=True, mute=False):
        audio = Audio(True, default); audio.linked = {90: (21, 'existing'), 91: (22, 'existing')}
        audio.mapping = obj(m.MAPPING, 65536, mute)
        audio.carries_signal = signal
        return audio
    audio = mapped(m.MAPPING, signal=False)
    try: m.reconcile(audio, state())
    except RuntimeError as error: assert 'no signal' in str(error), error
    else: raise AssertionError('a silent default must be reported')
    assert audio.default == DSP and audio.linked == {90: (21, 'existing'), 91: (22, 'existing')}
    audio = mapped(m.MAPPING)
    m.reconcile(audio, state())
    assert audio.default == m.MAPPING and audio.probes == [m.MAPPING], 'a live mapped default stays'
    # A muted mapping is the user's microphone mute (the mute key mutes the
    # default source): never sampled, never swapped for the unmuted DSP, still
    # selected when no default exists, and never forced back over the DSP (#316).
    for selected in (m.MAPPING, ''):
        audio = mapped(selected, signal=False, mute=True)
        m.reconcile(audio, state())
        assert audio.default == m.MAPPING and not audio.probes, selected
        # Muting while the mapping is sampled silences it; that is still a mute.
        audio = mapped(selected, signal=False)
        sample = audio.signal
        audio.signal = lambda source, audio=audio, sample=sample: (audio.mapping.update(mute=True), sample(source))[1]
        m.reconcile(audio, state())
        assert audio.default == m.MAPPING and audio.probes == [m.MAPPING], selected
    audio = mapped(DSP, signal=False, mute=True)
    m.reconcile(audio, state())
    assert audio.default == DSP and not audio.probes, 'must not force default onto muted stereo mapping'
    audio = mapped(DSP, signal=False)
    sample = audio.signal
    audio.signal = lambda source, audio=audio, sample=sample: (audio.mapping.update(mute=True), sample(source))[1]
    m.reconcile(audio, state())
    assert audio.default == DSP and audio.probes == [m.MAPPING], 'muting mid-probe must not force default onto muted stereo mapping'
    # A sample that could not be taken changes nothing and is reported.
    for selected in (DSP, m.MAPPING):
        audio = mapped(selected, signal=None)
        try: m.reconcile(audio, state())
        except RuntimeError as error: assert 'Could not sample' in str(error), error
        else: raise AssertionError('an unsampled mapping must be reported')
        assert audio.default == selected
    # The supervisor samples a default mapping once, not on every event.
    checked = set(); audio = mapped(m.MAPPING)
    m.reconcile(audio, state(), checked=checked); m.reconcile(audio, state(), checked=checked)
    assert audio.probes == [m.MAPPING] and audio.default == m.MAPPING and audio.routes == 1
    audio = mapped(m.MAPPING); m.reconcile(audio, state()); m.reconcile(audio, state())
    assert audio.probes == [m.MAPPING, m.MAPPING]
    # After an audio restart the mapping is rebuilt, possibly on recycled port
    # IDs, while the configured default still names it.
    audio = Audio(default=m.MAPPING); audio.carries_signal = False
    try: m.reconcile(audio, state(), checked=checked)
    except RuntimeError as error: assert 'no signal' in str(error), error
    else: raise AssertionError('a rebuilt silent mapping must be sampled')
    assert audio.probes == [m.MAPPING] and audio.default == DSP
    # Other inputs are the user's; the microphone is not even opened for them.
    audio = Audio(default='usb-mic'); audio.carries_signal = False
    m.reconcile(audio, state())
    assert audio.default == 'usb-mic' and not audio.probes and not audio.routes
    # A choice made while the mapping is sampled wins over the result.
    for signal in (True, False):
        for selected in (DSP, m.MAPPING):
            audio = mapped(selected, signal); audio.probe_choice = 'usb-mic'
            try: m.reconcile(audio, state())
            except RuntimeError: assert not signal
            else: assert signal, 'a silent mapping must be reported'
            assert audio.default == 'usb-mic', (signal, selected)
    audio = Audio(default='usb-mic'); audio.no_dsp = True
    try: m.reconcile(audio, state())
    except m.Deferred: pass
    else: raise AssertionError('Apple desktop without a mic array should defer safely')
    assert audio.calls == [('pactl', 'get-default-source')] and audio.default == 'usb-mic'
    # #99: apps that name no device follow the default route. A selected mapping
    # is checked once through that route; if WirePlumber links such a capture
    # elsewhere, the DSP becomes the default instead.
    checked = set(); audio = Audio(); m.reconcile(audio, state(), checked=checked)
    assert audio.default == m.MAPPING and audio.routes == 1
    m.reconcile(audio, state(), checked=checked)
    assert audio.routes == 1, 'the route is checked once per mapping'
    audio = Audio(); audio.feeds = {'audio_effect.j416-convolver.monitor'}
    try: m.reconcile(audio, state())
    except RuntimeError as error: assert 'reach audio_effect.j416-convolver.monitor' in str(error), error
    else: raise AssertionError('a misrouted default must be reported')
    assert audio.default == DSP
    checked = set(); audio = Audio(); audio.feeds = {'audio_effect.j416-convolver.monitor'}
    for attempt in range(3):
        try: m.reconcile(audio, state(), checked=checked)
        except RuntimeError: pass
    assert audio.default == DSP and audio.routes == 1, 'a misrouted mapping is not reselected on every event'
    stalled = [dict(id=1, type='PipeWire:Interface:Node', info={'props': {'node.name': m.MAPPING}}),
               dict(id=2, type='PipeWire:Interface:Node', info={'props': {'node.name': m.ROUTE_CLIENT}}),
               dict(id=41, type='PipeWire:Interface:Link', info={'output-node-id': 1, 'input-node-id': 2, 'state': 'init'}),
               dict(id=42, type='PipeWire:Interface:Link', info={'output-node-id': 9, 'input-node-id': 2, 'state': 'active'}),
               dict(id=43, type='PipeWire:Interface:Link', info={'output-node-id': 1, 'input-node-id': 2, 'state': 'error'})]
    assert m.sources_of(stalled, m.ROUTE_CLIENT) == {m.MAPPING}, 'unknown nodes and failed links are not feeds'
    audio = Audio(); audio.feeds = None
    m.reconcile(audio, state())
    assert audio.default == m.MAPPING, 'an unknown route changes nothing'
    audio = Audio(); audio.feeds = {'speakers.monitor'}; audio.route_choice = 'usb-mic'
    try: m.reconcile(audio, state())
    except RuntimeError: pass
    assert audio.default == 'usb-mic', 'a choice made during the route check wins'
    graph = [dict(id=1, type='PipeWire:Interface:Node', info={'props': {'node.name': m.MAPPING}}),
             dict(id=2, type='PipeWire:Interface:Node', info={'props': {'node.name': 'parec', 'application.name': m.ROUTE_CLIENT}}),
             dict(id=3, type='PipeWire:Interface:Node', info={'props': {'node.name': 'other'}}),
             dict(id=11, type='PipeWire:Interface:Port', info={'props': {'node.id': 1}}),
             dict(id=21, type='PipeWire:Interface:Port', info={'props': {'node.id': 2}}),
             dict(id=31, type='PipeWire:Interface:Port', info={'props': {'node.id': 3}}),
             dict(id=41, type='PipeWire:Interface:Link', info={'output-port-id': 11, 'input-port-id': 21}),
             dict(id=42, type='PipeWire:Interface:Link', info={'output-port-id': 11, 'input-port-id': 31})]
    assert m.sources_of(graph, m.ROUTE_CLIENT) == {m.MAPPING}
    # An earlier version mapped into a null sink whose monitor was the default
    # input. It is replaced by the source, keeping its selection and its gain
    # (the two controls in series, and a mute on either side).
    for selected, expected in ((m.LEGACY, m.MAPPING), ('usb-mic', 'usb-mic')):
        audio = Audio(default=selected)
        audio.legacy = (obj(m.MAPPING, 32768, False), obj(m.LEGACY, 65536, True))
        saved = state(); m.reconcile(audio, saved)
        assert ('pactl', 'unload-module', '41') in audio.calls and audio.legacy is None
        assert audio.existing and audio.default == expected, (selected, audio.default)
        assert m.gain(audio.mapping) == {'volume': [32768, 32768], 'mute': True}
        assert json.loads(saved.read_text()) == {'source': {'volume': [32768, 32768], 'mute': True}}
    # With the array missing the old mapping stays until it returns; a failure
    # after the swap still leaves a working default that the next pass maps.
    audio = Audio(default=m.LEGACY); audio.no_dsp = True
    audio.legacy = (obj(m.MAPPING, 65536, False), obj(m.LEGACY, 65536, False))
    try: m.reconcile(audio, state())
    except m.Deferred: pass
    assert audio.legacy and audio.default == m.LEGACY
    audio.no_dsp = False; audio.missing = 'input_FR'; saved = state()
    try: m.reconcile(audio, saved)
    except RuntimeError: pass
    else: raise AssertionError('missing port accepted')
    assert audio.legacy is None and audio.default == DSP
    audio.missing = None; m.reconcile(audio, saved)
    assert audio.default == m.MAPPING
    audio = Audio(); audio.legacy = (obj(m.MAPPING), obj(m.LEGACY))
    stranger = dict(LEGACY_MODULE, argument='sink_name=omarchy_asahi_mic')
    audio.modules = lambda: [stranger]
    try: m.reconcile(audio, state())
    except RuntimeError as error: assert 'does not own' in str(error), error
    else: raise AssertionError('a foreign sink must not be replaced')
    assert not any(call[1] == 'unload-module' for call in audio.calls if call[0] == 'pactl')
    for foreign in (dict(index='40', name='module-remap-source', argument='source_name=omarchy_asahi_mic master=' + DSP),
                    dict(index='40', name='module-null-sink', argument='sink_name=omarchy_asahi_mic media.class=Audio/Source/Virtual')):
        audio = Audio(True); audio.module = foreign
        try: m.reconcile(audio, state())
        except RuntimeError as error: assert 'does not own' in str(error), error
        else: raise AssertionError('a foreign source must not be mapped into or replaced')
        assert not audio.linked and not any(call[1] == 'unload-module' for call in audio.calls if call[0] == 'pactl')
    # 0.1.2 mapped into a virtual source of the same name, which the shell
    # gives no level meter. On upgrade it is replaced by the typed source,
    # keeping its selection and its gain.
    for selected, expected in ((m.MAPPING, m.MAPPING), (DSP, m.MAPPING), ('usb-mic', 'usb-mic')):
        audio = Audio(True, selected); audio.module = dict(VIRTUAL_MODULE)
        # PipeWire falls back to a monitor when the default source goes.
        audio.initial_input = 'headphones.monitor'
        audio.linked = {90: (21, 'virtual'), 91: (22, 'virtual')}
        audio.mapping = obj(m.MAPPING, 52429, False)
        saved = state(); saved.write_text(json.dumps({'source': {'volume': [65536, 65536], 'mute': False}}))
        m.reconcile(audio, saved)
        assert ('pactl', 'unload-module', '39') in audio.calls, audio.calls
        assert audio.module['name'] == 'module-remap-source' and m.owned(audio.module)
        assert audio.default == expected, (selected, audio.default)
        assert m.gain(audio.mapping) == {'volume': [52429, 52429], 'mute': False}, 'the 0.1.2 gain carries over'
        assert json.loads(saved.read_text()) == {'source': {'volume': [52429, 52429], 'mute': False}}
        assert sum(1 for call in audio.calls if call[:2] == ('pactl', 'load-module')) == 1, 'one MacBook Microphone'
    # With the array missing the 0.1.2 source stays until it returns.
    audio = Audio(True, m.MAPPING); audio.module = dict(VIRTUAL_MODULE); audio.no_dsp = True
    try: m.reconcile(audio, state())
    except m.Deferred: pass
    assert audio.module == VIRTUAL_MODULE and audio.default == m.MAPPING
    # WirePlumber links the mono port to the left side (the remap source's
    # target): the mapper waits for that link, links only the right side, and
    # takes WirePlumber's link made at the same moment as its own.
    for delay in (0, 3):
        audio = Audio(); audio.wireplumber_links = delay
        m.reconcile(audio, state())
        assert [call[-1] for call in audio.calls if call[0] == 'pw-link'] == ['22'], audio.calls
        assert sorted(input_ for input_, _ in audio.linked.values()) == [21, 22] and audio.default == m.MAPPING
    class Racing(Audio):
        def run(self, *args):
            if args[0] == 'pw-link' and args[-1] == '21' and not any(input_ == 21 for input_, _ in self.linked.values()):
                self.next_id += 1; self.linked[self.next_id] = (21, None)
            return super().run(*args)
    audio = Racing()
    m.reconcile(audio, state())
    assert sorted(input_ for input_, _ in audio.linked.values()) == [21, 22] and audio.default == m.MAPPING, 'a link WirePlumber made first is no failure'
    # A link WirePlumber left failed holds the ports: it is replaced, not
    # taken for a working one.
    class Stuck(Audio):
        def graph(self):
            graph = super().graph()
            for item in graph:
                if item.get('id') == 80: item['info']['state'] = 'error'
            return graph
    audio = Stuck(); audio.linked = {80: (21, None)}
    m.reconcile(audio, state())
    assert ('pw-link', '-d', '80') in audio.calls and 80 not in audio.linked, audio.calls
    assert sorted(input_ for input_, _ in audio.linked.values()) == [21, 22] and audio.default == m.MAPPING
    legacy_state = state(); legacy_state.write_text(json.dumps({'sink': {'volume': [65536, 65536], 'mute': False}, 'monitor': {'volume': [32768, 32768], 'mute': False}}))
    audio = Audio(); m.reconcile(audio, legacy_state)
    assert m.gain(audio.mapping) == {'volume': [32768, 32768], 'mute': False}, 'legacy saved gain carries over'
    # The array's DSP can vanish after mapping (#99: WirePlumber left its
    # filter half-built on the M2 Max). The mapping then carries silence:
    # hand capture to a plugged-in real input rather than WirePlumber's
    # fallback (a monitor), tell the user once the loss lasts, and select the
    # mapping again when the array returns unless the user chose otherwise.
    def source(name, priority, klass='sound', available=None):
        ports = [{'name': '[In] Port', 'availability': available}] if available else []
        return dict(name=name, ports=ports, active_port='[In] Port' if available else None, monitor_source='',
                    properties={'priority.session': str(priority), 'device.class': klass}, volume={}, mute=False)
    unplugged = source('headset', 1, available='not available')
    plugged = source('headset', 1, available='available')
    usb = source('usb-mic', 5)
    other = source('other-mic', 0)
    headphones_monitor = dict(source('headphones.monitor', 1000, 'monitor'), monitor_source='headphones')
    raw = source('alsa_input.platform-sound.RawMics', 2000)
    class LostDsp(Audio):
        inputs = [unplugged]; ignored = ()
        def objects(self, kind):
            if kind == 'sources':
                return ([] if self.no_dsp else [obj(DSP)]) + [headphones_monitor, raw, *self.inputs] + ([copy.deepcopy(self.mapping)] if self.existing else [])
            return super().objects(kind)
        def run(self, *args):
            if args[1:2] == ('set-default-source',) and args[2] in self.ignored:
                self.calls.append(args); return ''
            return super().run(*args)
    def lost(inputs=(usb, other)):
        m.outage.update(since=None, notified=False, repaired=False)
        audio = LostDsp(True, m.MAPPING); audio.linked = {90: (21, 'existing'), 91: (22, 'existing')}
        audio.mapping = obj(m.MAPPING, 65536, False)
        audio.inputs = [dict(item) for item in inputs]; audio.no_dsp = True
        return audio
    def deferred(audio, saved):
        try: m.reconcile(audio, saved)
        except m.Deferred: pass
        else: raise AssertionError('a missing array must defer')
    def marker(saved):
        return m.claim(saved)
    assert m.real_inputs([obj(m.MAPPING), usb]) == ['usb-mic'], 'the mapping is never its own fallback'
    later = time.monotonic() + m.OUTAGE_GRACE + 1
    for inputs, expected in (([unplugged], m.MAPPING), ([unplugged, usb], 'usb-mic'), ([plugged], 'headset')):
        audio = lost(inputs); saved = state()
        deferred(audio, saved)
        assert audio.default == expected, audio.default
        assert marker(saved) == (None if expected == m.MAPPING else expected)
        assert not audio.notices and m.outage_due() is not None, 'a fresh loss is not announced yet'
        # A lasting loss first restarts WirePlumber (#1028 leaves the rebuilt
        # graph hidden), then is announced once if it outlasts that too.
        with mock.patch.object(m.time, 'monotonic', return_value=later):
            deferred(audio, saved); deferred(audio, saved)
        assert audio.restarts == 1 and not audio.notices, 'a lasting loss restarts WirePlumber once before any notice'
        assert m.recheck['at'] is not None, 'a repair schedules a look at the rebuilt graph'
        m.recheck['at'] = None
        with mock.patch.object(m.time, 'monotonic', return_value=later + m.OUTAGE_GRACE + 1):
            deferred(audio, saved); deferred(audio, saved)
        assert audio.restarts == 1 and len(audio.notices) == 1 and audio.notices[0][-4:] == ('omarchy-audio-watchdog', '--repair', 'stack', '--manual'), 'one notice per lasting outage'
        assert m.outage_due() is None
    # A closed lid cuts the microphones off: no repair or notice until it has
    # been open for the grace too.
    audio = lost(); audio.lid = True; saved = state(); deferred(audio, saved)
    with mock.patch.object(m.time, 'monotonic', return_value=later):
        deferred(audio, saved)
    with mock.patch.object(m.time, 'monotonic', return_value=later + m.OUTAGE_GRACE + 1):
        deferred(audio, saved)
    assert audio.restarts == 0 and not audio.notices, 'a closed lid is not a lost array'
    audio.lid = False
    with mock.patch.object(m.time, 'monotonic', return_value=later + 2 * m.OUTAGE_GRACE + 1):
        deferred(audio, saved)
    assert audio.restarts == 0, 'the grace starts again when the lid opens, not at the last closed pass'
    with mock.patch.object(m.time, 'monotonic', return_value=later + 3 * m.OUTAGE_GRACE + 1):
        deferred(audio, saved)
    assert audio.restarts == 1, 'a loss that outlasts the open lid is still repaired'
    m.recheck['at'] = None
    # A built-in card the user switched off is announced, never "repaired".
    audio = lost(); audio.cards[0]['active_profile'] = 'off'; saved = state()
    deferred(audio, saved)
    with mock.patch.object(m.time, 'monotonic', return_value=later):
        deferred(audio, saved)
    assert audio.restarts == 0 and len(audio.notices) == 1, 'a disabled card is not a lost graph'
    audio.cards[0]['active_profile'] = 'HiFi'
    audio.no_dsp = False
    m.reconcile(audio, saved)
    assert audio.default == m.MAPPING and audio.probes == [m.MAPPING] and marker(saved) is None
    assert m.outage['since'] is None, 'a present array ends the outage'
    # A short loss (card or audio restart) is never announced.
    audio = lost(); saved = state(); deferred(audio, saved)
    audio.no_dsp = False; m.reconcile(audio, saved)
    with mock.patch.object(m.time, 'monotonic', return_value=later):
        audio.no_dsp = True; deferred(audio, saved)
    assert not audio.notices
    # An audio restart during a loss drops the mapping: no pending notice, so
    # the watcher does not wake early while the array stays missing.
    audio = lost(); saved = state(); deferred(audio, saved)
    assert m.outage_due() is not None
    audio.existing = False; audio.linked = {}; audio.module = None
    deferred(audio, saved)
    assert m.outage_due() is None and not audio.notices
    # A muted mapping is the user's mute; an ignored switch is not a claim.
    audio = lost(); audio.mapping['mute'] = True; saved = state()
    deferred(audio, saved)
    assert audio.default == m.MAPPING and marker(saved) is None
    audio = lost(); audio.ignored = ('usb-mic',); saved = state()
    deferred(audio, saved)
    assert audio.default == m.MAPPING and marker(saved) is None
    # Choosing another real input ends the claim, even after an audio restart
    # removed the mapping; choosing the fallback again is then the user's own.
    for restarted in (False, True):
        audio = lost(); saved = state(); deferred(audio, saved)
        if restarted: audio.existing = False; audio.linked = {}; audio.module = None
        audio.default = 'other-mic'; deferred(audio, saved); audio.default = 'usb-mic'; deferred(audio, saved)
        audio.no_dsp = False; m.reconcile(audio, saved)
        assert audio.default == 'usb-mic' and not audio.probes and marker(saved) is None, restarted
    # Losing the claimed input (unplugged) hands over again, or keeps the claim
    # so the returning array still takes over from the monitor left behind.
    for remaining, expected in (([other], 'other-mic'), ([], 'headphones.monitor')):
        audio = lost(); saved = state(); deferred(audio, saved)
        audio.inputs = [dict(item) for item in remaining]; audio.default = 'headphones.monitor'
        deferred(audio, saved)
        assert audio.default == expected and marker(saved) == (expected if remaining else 'usb-mic')
        audio.no_dsp = False; m.reconcile(audio, saved)
        assert audio.default == m.MAPPING and marker(saved) is None
    # On return, a silent or unsampled mapping leaves the working fallback.
    for signal, error in ((False, 'no signal'), (None, 'Could not sample')):
        audio = lost(); saved = state(); deferred(audio, saved)
        audio.no_dsp = False; audio.carries_signal = signal
        try: m.reconcile(audio, saved)
        except RuntimeError as problem: assert error in str(problem), problem
        else: raise AssertionError('a failed return must be reported')
        assert audio.default == 'usb-mic' and marker(saved) == 'usb-mic', signal
        audio.carries_signal = True; m.reconcile(audio, saved)
        assert audio.default == m.MAPPING and marker(saved) is None, 'a later live mapping is selected again'
    # A muted fallback waits: the array never unmutes capture.
    audio = lost(); saved = state(); deferred(audio, saved)
    audio.inputs[0]['mute'] = True; audio.no_dsp = False
    m.reconcile(audio, saved)
    assert audio.default == 'usb-mic' and not audio.probes and marker(saved) == 'usb-mic'
    audio.inputs[0]['mute'] = False; m.reconcile(audio, saved)
    assert audio.default == m.MAPPING and marker(saved) is None
    # A choice seen during setup drops the claim.
    class Diverging(LostDsp):
        def graph(self):
            if self.default == 'usb-mic' and not self.no_dsp: self.default = 'other-mic'
            return super().graph()
    audio = lost(); audio.__class__ = Diverging; saved = state(); deferred(audio, saved)
    audio.no_dsp = False; m.reconcile(audio, saved)
    assert audio.default == 'other-mic' and marker(saved) is None
    audio.__class__ = LostDsp; audio.default = 'usb-mic'; m.reconcile(audio, saved)
    assert audio.default == 'usb-mic'
    # A choice made while the returning mapping is sampled wins.
    audio = lost(); saved = state(); deferred(audio, saved)
    audio.no_dsp = False; audio.probe_choice = 'other-mic'
    m.reconcile(audio, saved)
    assert audio.default == 'other-mic' and marker(saved) is None
    m.outage.update(since=None, notified=False, repaired=False)
    for selected in (DSP, 'usb-mic', ''):
        for failure in (False, True):
            audio = Audio(default=selected); audio.auto_input = True
            if failure: audio.missing = 'input_FR'
            try: m.reconcile(audio, state())
            except RuntimeError:
                assert failure
            else: assert not failure
            expected = selected if failure or selected == 'usb-mic' else m.MAPPING
            assert audio.default == expected, 'module auto-selection must not steal a source or survive failed links'
    for missing in ('capture_AUX0', 'input_FL', 'input_FR'):
        audio = Audio(); audio.missing = missing
        try: m.reconcile(audio, state())
        except RuntimeError: pass
        else: raise AssertionError('missing port accepted')
        assert audio.default == DSP and not audio.existing
    for existing in (False, True):
        audio = Audio(existing); audio.fail_link = 22
        if existing: audio.linked = {90: (21, 'existing')}
        try: m.reconcile(audio, state())
        except RuntimeError: pass
        else: raise AssertionError('failed link accepted')
        assert audio.default == DSP and audio.existing == existing
        assert audio.linked == ({90: (21, 'existing')} if existing else {}), 'rollback must preserve old links'
    for failure in ('fail_module', 'fail_query', 'fail_graph'):
        audio = Audio(); setattr(audio, failure, True)
        try: m.reconcile(audio, state())
        except RuntimeError: pass
        else: raise AssertionError('live failure suppressed')
        assert audio.default == DSP and not audio.existing
    audio = Audio(); audio.concurrent = True
    m.reconcile(audio, state())
    assert audio.default == 'usb-mic', 'concurrent user selections must win'
    audio = Audio(True, m.MAPPING); audio.linked = {90: (21, 'existing'), 91: (22, 'existing')}
    saved = state(); m.reconcile(audio, saved)
    audio.existing = False; audio.linked = {}; audio.module = None; audio.default = DSP
    m.reconcile(audio, saved)
    assert m.gain(audio.mapping) == {'volume': [27525, 27525], 'mute': True}, 'restart must recover owned mapped gain'
    bad = state(); bad.write_text('{invalid')
    audio = Audio()
    try: m.reconcile(audio, bad)
    except ValueError: pass
    else: raise AssertionError('corrupt saved state accepted')
    assert not audio.existing and audio.default == DSP
    runtime = directory / 'runtime'; runtime.mkdir()
    with mock.patch.dict(os.environ, {}, clear=True):
        try: m.run_once(Audio(), runtime, state())
        except m.Deferred: pass
        else: raise AssertionError('absent session was not explicitly deferred')
        (runtime / 'pipewire-0').touch()
        audio = Audio(); audio.fail_query = True
        try: m.run_once(audio, runtime, state())
        except RuntimeError: pass
        else: raise AssertionError('broken live session was deferred')
    entered = threading.Event()
    def concurrent():
        with m.mapping_lock(runtime): entered.set()
    with m.mapping_lock(runtime):
        thread = threading.Thread(target=concurrent); thread.start()
        assert not entered.wait(0.1), 'mapping operations must serialize'
    thread.join(2); assert entered.is_set()
    audio = Audio(True); audio.linked = {90: (21, 'existing'), 91: (22, 'existing')}; saved = state()
    passes = [0]
    def operation():
        passes[0] += 1
        if passes[0] == 2: audio.existing = False; audio.linked = {}; audio.module = None; audio.default = DSP
        if passes[0] == 3: raise KeyboardInterrupt()
        m.reconcile(audio, saved)
    with mock.patch.object(m.time, 'sleep'):
        try: m.supervise(operation, wait=lambda: None)
        except KeyboardInterrupt: pass
    assert audio.existing and len(audio.linked) == 2 and m.gain(audio.mapping)['mute'], 'supervisor must rebuild lost nodes and gain'
    audio = Audio(); saved = state(); passes = [0]
    def retry_operation():
        passes[0] += 1
        if passes[0] == 3: raise KeyboardInterrupt()
        audio.fail_module = passes[0] == 1
        m.reconcile(audio, saved)
    with mock.patch.object(m.time, 'sleep'):
        try: m.supervise(retry_operation, wait=lambda: None)
        except KeyboardInterrupt: pass
    assert audio.existing and len(audio.linked) == 2, 'supervisor must retry a failed live repair'
    # The watcher sleeps on pactl events instead of polling: device events wake
    # it once they settle, application and stream events never do, a steady
    # stream cannot starve repair, and a lost subscription still yields one.
    def feed(script, command=None, **options):
        sub = m.Subscription(command=command or ['bash', '-c', script], **dict(dict(quiet=0.1, settle=1.0, backstop=0.6, retry=0.05), **options))
        sub.start(); sub.last_full = time.monotonic(); return sub
    def timed(sub):
        start = time.monotonic(); sub.wait(); elapsed = time.monotonic() - start; sub.stop(); return elapsed
    elapsed = timed(feed("echo \"Event 'new' on source #7\"; sleep 3"))
    assert 0.1 <= elapsed < 0.6, ('device event must wake after the quiet interval', elapsed)
    elapsed = timed(feed("echo \"Event 'change' on server #0\"; sleep 3"))
    assert 0.1 <= elapsed < 0.6, ('a default device switch must wake the watcher', elapsed)
    elapsed = timed(feed("echo \"Event 'new' on client #9\"; echo \"Event 'change' on sink-input #4\"; echo \"Event 'change' on sink #1\"; echo \"Event 'change' on source #1\"; sleep 3"))
    assert elapsed >= 0.6, ('stream start and stop must not wake before the backstop', elapsed)
    # A change of the mapping's own source (gain, mute) wakes a save-only
    # pass, so an audio restart never restores an older unmuted state; other
    # sources' changes still wake nothing, and a device event still repairs.
    m.mapping_index['value'] = '5'
    sub = feed("echo \"Event 'change' on source #5\"; sleep 3"); start = time.monotonic(); result = sub.wait(); elapsed = time.monotonic() - start; sub.stop()
    assert result is True and 0.1 <= elapsed < 0.6, (result, elapsed)
    sub = feed("echo \"Event 'change' on source #51\"; sleep 3"); result = sub.wait(); sub.stop()
    assert result is False, 'another source changing is not the mapping'
    sub = feed("echo \"Event 'change' on source #5\"; echo \"Event 'new' on sink #1\"; sleep 3"); result = sub.wait(); sub.stop()
    assert result is False, 'a device event with it is a full repair'
    # Save-only wakes never push the backstop out: a microphone in constant
    # use still gets its full repair pass on time.
    sub = feed("while true; do echo \"Event 'change' on source #5\"; sleep 0.15; done")
    results = []; start = time.monotonic()
    while time.monotonic() - start < 1.5:
        results.append(sub.wait())
        if results[-1] is False: break
    sub.stop()
    assert results[-1] is False and True in results[:-1] and time.monotonic() - start < 1.2, results
    m.mapping_index['value'] = None
    saves = []
    def saving(save=False):
        saves.append(save)
        if len(saves) == 3: raise KeyboardInterrupt()
    answers = iter([True, False])
    try: m.supervise(saving, wait=lambda: next(answers))
    except KeyboardInterrupt: pass
    assert saves == [False, True, False], saves
    # Events keep coming well inside the quiet interval for three times the
    # settle cap, so only the cap ends the wait, however slow the machine's
    # timers. The cap counts from the first event, so timing starts at one.
    emitter = ("import time\n"
               "for _ in range(60):\n"
               "    print(\"Event 'new' on sink #1\", flush=True); time.sleep(0.05)\n"
               "time.sleep(3)\n")
    steady = feed(None, command=[sys.executable, '-u', '-c', emitter], quiet=0.5)
    m.select.select([steady.process.stdout], [], [], 10); steady.last_full = time.monotonic()
    elapsed = timed(steady)
    assert 0.9 <= elapsed < 1.5, ('a steady event stream must repair at the settle cap', elapsed)
    sub = feed("sleep 3"); start = time.monotonic(); sub.wait(0.2); elapsed = time.monotonic() - start; sub.stop()
    assert 0.2 <= elapsed < 0.5, ('a pending lost-array notice shortens the wait', elapsed)
    sub = feed('exit 0'); elapsed = timed(sub)
    assert elapsed < 0.5 and sub.process is None, 'a lost subscription must yield a repair and resubscribe later'
    assert timed(m.Subscription(command=['/nonexistent/pactl'], retry=0.05)) < 0.5, 'a missing subscriber must degrade to a paced retry'
    # A device that appears while nothing listens (the DSP at login, or after
    # pipewire-pulse restarts) is mapped: the supervisor subscribes before its
    # first pass, and every resubscription is followed by a pass at once.
    sub = m.Subscription(command=['bash', '-c', "sleep 3; echo \"Event 'new' on source #7\""], backstop=60.0, retry=0.05)
    start = time.monotonic(); result = sub.wait(); elapsed = time.monotonic() - start
    assert result is False and elapsed < 0.5 and sub.process is not None, ('a new subscription is followed by a pass', result, elapsed)
    sub.stop()
    order = []
    class Recorded:
        def __init__(self, **options): order.append(('subscription', options.get('stale')))
        def start(self): order.append('subscribe'); return True
        def wait(self, limit=None): raise KeyboardInterrupt()
        def stop(self): order.append('stop')
    with mock.patch.object(m, 'Subscription', Recorded):
        try: m.supervise(lambda save=False: order.append('pass'))
        except KeyboardInterrupt: pass
    assert order == [('subscription', None), 'subscribe', 'pass', 'stop'], order
    # A replaced program is noticed while events keep arriving, and only then.
    looks = []
    def stale():
        looks.append(time.monotonic()); return len(looks) >= 2
    sub = feed("while true; do echo \"Event 'change' on source #5\"; sleep 0.05; done", backstop=60.0, stale=stale, poll=0.2)
    m.mapping_index['value'] = '5'
    results = []; start = time.monotonic()
    while time.monotonic() - start < 2:
        results.append(sub.wait())
        if results[-1] == m.RELOAD: break
    sub.stop(); m.mapping_index['value'] = None
    assert results[-1] == m.RELOAD and len(looks) == 2 and time.monotonic() - start < 1.5, (results, looks)
    sub = feed('sleep 3', backstop=0.5, stale=lambda: False, poll=0.1)
    assert sub.wait() is False, 'an unchanged program never stops the wait'
    sub.stop()
    # The poll runs across waits: events that end each wait sooner than the
    # poll interval never postpone it, nor does a subscriber that keeps dying.
    looks = []
    sub = feed("while true; do echo \"Event 'new' on sink #1\"; sleep 0.3; done", quiet=0.05, settle=0.1, backstop=60.0, stale=stale, poll=0.5)
    results = []; start = time.monotonic()
    while time.monotonic() - start < 3:
        results.append(sub.wait())
        if results[-1] == m.RELOAD: break
    sub.stop()
    assert results[-1] == m.RELOAD and False in results and time.monotonic() - start < 2.0, (results, looks)
    looks = []
    sub = m.Subscription(command=['bash', '-c', 'exit 0'], retry=0.05, stale=stale, poll=0.3)
    results = []; start = time.monotonic()
    while time.monotonic() - start < 3:
        results.append(sub.wait())
        if results[-1] == m.RELOAD: break
    sub.stop()
    assert results[-1] == m.RELOAD and time.monotonic() - start < 2.0, (results, looks)
    # A moment after subscribing the watcher looks once more, for a device
    # that appeared before pactl had registered its subscription.
    sub = feed('sleep 5', backstop=60.0)
    start = time.monotonic(); result = sub.wait(); elapsed = time.monotonic() - start
    assert result is False and 0.8 <= elapsed < 1.5, ('a pass follows a moment after subscribing', elapsed)
    start = time.monotonic(); sub.wait(0.3); assert time.monotonic() - start >= 0.3, 'only once'
    sub.stop()
    # On RELOAD the supervisor stops its subscriber and runs the new program;
    # if that cannot run, the old code carries on with a full pass.
    events = []
    class Replaced:
        def replaced(self): return False
        def run(self): events.append('run')
    class Watched:
        def __init__(self, **options): pass
        def start(self): return True
        def wait(self, limit=None):
            if len(events) > 3: raise KeyboardInterrupt()
            return m.RELOAD
        def stop(self): events.append('stop')
    passes = []
    with mock.patch.object(m, 'Subscription', Watched):
        try: m.supervise(lambda save=False: passes.append(save), program=Replaced())
        except KeyboardInterrupt: pass
    assert events[:4] == ['stop', 'run', 'stop', 'run'] and passes[:3] == [False, False, False], (events, passes)
# The watcher's program counts as replaced once a different file is in place,
# unchanged since the previous look, and no pacman transaction is running (a
# lock no pacman holds is stale). A missing or unrunnable file is never run,
# and one that fails to run is tried again later, backing off.
with tempfile.TemporaryDirectory() as temporary:
    directory = Path(temporary); path = directory / 'omarchy-audio-asahi-mic-map'; lock = directory / 'db.lck'
    pacman = [True]
    def put(text, mode=0o755):
        new = directory / 'new'; new.write_text(text); new.chmod(mode); os.replace(new, path)
    def watched(): return m.Program(path, lock=lock, running=lambda: pacman[0])
    put('old')
    program = watched()
    assert not program.replaced() and not program.replaced(), 'the started program is current'
    put('new')
    assert not program.replaced(), 'a file just written may still be changing'
    assert program.replaced(), 'a replaced file unchanged since the previous look is run'
    program = watched()
    put('newer'); lock.touch()
    assert not program.replaced() and not program.replaced() and not program.replaced(), 'not while pacman holds its lock'
    pacman[0] = False
    assert program.replaced(), 'a lock no pacman holds is stale'
    lock.unlink()
    program = watched()
    path.unlink()
    assert not program.replaced() and not program.replaced(), 'a removed program is not run'
    put('not executable', 0o644)
    assert not program.replaced() and not program.replaced(), 'an unrunnable program is not run'
    clock = [1000.0]
    with mock.patch.object(m.os, 'execv', side_effect=OSError('Text file busy')), mock.patch.object(m.time, 'monotonic', lambda: clock[0]):
        program = watched(); put('busy')
        program.replaced(); assert program.replaced()
        program.run()
        assert not program.replaced(), 'a program that would not run waits out a back-off'
        clock[0] += 2.0
        assert program.replaced(), 'and is then tried again'
        program.run(); clock[0] += 2.0
        assert not program.replaced(), 'the back-off grows'
        clock[0] += 2.0
        assert program.replaced()
assert m.Program(Path('/nonexistent')).lock == m.PACMAN_LOCK
# The live probe reads float samples from the mapping through parec: any
# non-zero sample, however quiet, is signal; zeros (either sign) are digital
# silence; a recorder that yields nothing is unknown.
with tempfile.TemporaryDirectory() as temporary:
    fake = Path(temporary) / 'parec'
    def probe(script, timeout=1.0):
        fake.write_text('#!/bin/bash\n' + script + '\n'); fake.chmod(0o755)
        with mock.patch.dict(os.environ, {'PATH': temporary + os.pathsep + os.environ['PATH']}):
            start = time.monotonic(); result = m.Audio().signal(m.MAPPING, timeout); return result, time.monotonic() - start
    floats = 'python3 -c "import struct, sys; sys.stdout.buffer.write(struct.pack(\'<%df\' % {0}, *{1}))"; sleep 5'
    result, elapsed = probe('[[ $1 == --device=omarchy_asahi_mic && $* == *--format=float32le* ]] || exit 1; ' + floats.format(2049, '[0.0] * 2048 + [1e-7]'))
    assert result is True and elapsed < 0.9, ('a quiet non-zero sample is signal', elapsed)
    result, elapsed = probe(floats.format(8192, '[0.0, -0.0] * 4096'))
    assert result is False and 0.9 <= elapsed < 2.5, ('digital silence is not signal', elapsed)
    result, elapsed = probe('exit 1')
    assert result is None and elapsed < 0.9, 'a recorder that yields nothing is unknown'
    with mock.patch.dict(os.environ, {'PATH': str(Path(temporary) / 'missing')}):
        assert m.Audio().signal(m.MAPPING, 1.0) is None, 'a missing recorder is unknown'
with mock.patch.object(m.Audio, 'run', return_value='536870912\tmodule-null-sink\tsink_name=omarchy_asahi_mic omarchy.asahi-mic.owner=test\t1'):
    assert m.Audio().modules()[0]['index'] == '536870912'
listing = '536870911\tlibpipewire-module-rt\t{\n            nice.level    = -11\n        }\t\n536870912\tmodule-null-sink\tsink_name=omarchy_asahi_mic\t1'
with mock.patch.object(m.Audio, 'run', return_value=listing):
    assert [module['index'] for module in m.Audio().modules()] == ['536870911', '536870912'], 'multi-line module arguments must not break rollback'
# Apps show the mapping by its family name, as macOS does: the MacBook's name on
# a MacBook, "Built-in" on any other Mac, never a board code. The name is one
# quoted value inside sink_properties, with the ownership marker still there.
with tempfile.TemporaryDirectory() as temporary:
    for model, name in (('Apple MacBook Pro (14-inch, M1 Pro, 2021)\0', 'MacBook Microphone'),
                        ('Apple MacBook Air (13-inch, M2, 2022)\0', 'MacBook Microphone'),
                        ('Apple iMac (24-inch, 4x USB-C, M1, 2021)\0', 'Built-in Microphone'),
                        (None, 'Built-in Microphone')):
        path = Path(temporary) / 'model'
        path.unlink(missing_ok=True)
        if model is not None: path.write_text(model)
        with mock.patch.object(m, 'MODEL', path):
            audio = Audio()
            m.reconcile(audio, Path(temporary) / 'state.json')
        load = next(call for call in audio.calls if call[:2] == ('pactl', 'load-module'))
        properties = next(arg for arg in load if arg.startswith('source_properties='))
        assert properties.startswith("source_properties='device.description=\"" + name + "\" ") and properties.endswith("'"), properties
        assert 'AsahiMicrophone' not in properties and m.OWNER + '=' in properties and 'media.class' not in properties
        assert m.owned(audio.module), 'the quoted name must not hide the mapping from its owner'
# WirePlumber's stale hidden ids (#1028, seen after a re-login) make pw-link
# fail with EPERM: the mapper restarts WirePlumber so the next event relinks,
# at most once per interval however often the links keep failing. Other link
# failures never restart it.
with tempfile.TemporaryDirectory() as temporary:
    stamp = Path(temporary) / 'run/omarchy-asahi-mic.repaired'
    refused = 'pw-link -L: failed to link ports: Operation not permitted'
    for attempt in range(3):
        audio = Audio(); audio.stamp = stamp; audio.fail_link = 21; audio.link_error = refused
        try: m.reconcile(audio, Path(temporary) / 'state.json')
        except RuntimeError as error: assert 'Operation not permitted' in str(error)
        else: raise AssertionError('a refused link must fail the mapping')
        assert audio.restarts == (1 if attempt == 0 else 0), (attempt, audio.restarts)
        assert not audio.linked, 'a refused mapping is rolled back'
    assert m.recheck['at'] is not None; m.recheck['at'] = None
    stamp.write_text(repr(time.monotonic() - m.REPAIR_INTERVAL - 1))
    audio = Audio(); audio.stamp = stamp; audio.fail_link = 21; audio.link_error = refused
    try: m.reconcile(audio, Path(temporary) / 'state.json')
    except RuntimeError: pass
    assert audio.restarts == 1, 'the repair is allowed again after its interval'
    audio = Audio(); audio.stamp = Path(temporary) / 'other'; audio.fail_link = 21
    try: m.reconcile(audio, Path(temporary) / 'state.json')
    except RuntimeError: pass
    assert audio.restarts == 0, 'other link failures never restart WirePlumber'
# pw-link's EPERM is recognised in English whatever the session's language.
with mock.patch.object(m.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, '', '')) as run, \
        mock.patch.dict(os.environ, {'LC_ALL': 'de_DE.UTF-8', 'LANG': 'de_DE.UTF-8'}):
    m.Audio().run('pw-link', '-L', '1', '2')
    assert run.call_args.kwargs['env']['LC_ALL'] == 'C' and run.call_args.kwargs['env']['LANG'] == 'de_DE.UTF-8'
# A restart that cannot run leaves the refused-link error as the mapping's.
with tempfile.TemporaryDirectory() as temporary:
    class Unrestartable(Audio):
        def restart_session_manager(self, reason): raise subprocess.CalledProcessError(1, 'systemctl')
    m.recheck["at"] = None
    audio = Unrestartable(); audio.stamp = Path(temporary) / 'stamp'; audio.fail_link = 21
    audio.link_error = 'pw-link -L: failed to link ports: Operation not permitted'
    try: m.reconcile(audio, Path(temporary) / 'state.json')
    except RuntimeError as error: assert 'Operation not permitted' in str(error), error
    else: raise AssertionError('a refused link must fail the mapping')
    assert m.recheck['at'] is None, 'no re-check follows a restart that did not happen'
# The watchdog owns the restart: the mapper asks it, in a unit of its own so
# the shell is never left stopped by a mapper that stops waiting. A restart
# it defers (a logout, the lock screen, another repair) costs no attempt and
# is asked for again half a minute later; one it refuses or fails does.
with tempfile.TemporaryDirectory() as temporary:
    class Declined(Audio):
        code = 75
        def restart_session_manager(self, reason): self.restarts += 1; return self.code
    stamp = Path(temporary) / 'stamp'
    audio = Declined(); audio.stamp = stamp; audio.fail_link = 21
    audio.link_error = 'pw-link -L: failed to link ports: Operation not permitted'
    try: m.reconcile(audio, Path(temporary) / 'state.json')
    except RuntimeError: pass
    assert audio.restarts == 1 and m.recheck['at'] is None and not stamp.exists(), 'a deferred restart costs nothing'
    audio.code = 76
    try: m.reconcile(audio, Path(temporary) / 'state.json')
    except RuntimeError: pass
    assert audio.restarts == 2 and m.recheck['at'] is None and stamp.exists(), 'a refused restart waits out the interval'
    m.outage.update(since=None, notified=False, repaired=False)
    audio = Declined(); audio.stamp = Path(temporary) / 'outage'; audio.existing = True; audio.no_dsp = True
    with mock.patch.object(m.time, 'monotonic', return_value=5000.0):
        try: m.reconcile(audio, Path(temporary) / 'state.json')
        except m.Deferred: pass
    with mock.patch.object(m.time, 'monotonic', return_value=5000.0 + m.OUTAGE_GRACE):
        try: m.reconcile(audio, Path(temporary) / 'state.json')
        except m.Deferred: pass
        assert audio.restarts == 1 and not audio.notices and not m.outage['notified'], 'a deferred repair is no reason to give up'
        assert 29 <= m.outage_due() <= 30, m.outage_due()
    m.outage.update(since=None, notified=False, repaired=False)
for code in (0, 75, 76, 1):
    with mock.patch.object(m.subprocess, 'run', return_value=subprocess.CompletedProcess([], code, b'', b'')) as call:
        assert m.Audio().restart_session_manager('links refused') == code
        args = call.call_args.args[0]
        assert args[:3] == ['systemd-run', '--user', '--wait'] and '--unit=omarchy-audio-repair-%d' % os.getpid() in args, args
        assert args[-5:] == ['omarchy-audio-watchdog', '--repair', 'wireplumber', '--reason', 'links refused'], args
# asahi-audio ab1b469 names the DSP's mono port MONO instead of AUX0: either
# one is mapped, and so is a capture side PipeWire negotiated down to one MONO
# port; a DSP or capture side that offers both shapes is never mapped.
with tempfile.TemporaryDirectory() as temporary:
    for dsp_ports, capture_ports, links in ((['capture_MONO'], ['input_FL', 'input_FR'], [21, 22]),
                                            (['capture_MONO'], ['input_MONO'], [21]),
                                            (['capture_AUX0'], ['input_FL', 'input_FR'], [21, 22])):
        audio = Audio(); audio.dsp_ports = dsp_ports; audio.capture_ports = capture_ports
        m.reconcile(audio, Path(temporary) / 'mono.json')
        assert audio.default == m.MAPPING and sorted(input_ for input_, _ in audio.linked.values()) == links, (dsp_ports, capture_ports, audio.linked)
    for dsp_ports, capture_ports in ((['capture_AUX0', 'capture_MONO'], ['input_FL', 'input_FR']),
                                     (['capture_AUX0', 'capture_AUX0', 'capture_MONO'], ['input_FL', 'input_FR']),
                                     (['capture_AUX0'], ['input_FL', 'input_FR', 'input_MONO']),
                                     (['capture_AUX0'], ['input_FL', 'input_FR', 'input_MONO', 'input_MONO']),
                                     (['capture_MONO'], ['input_MONO', 'input_FL', 'input_FL', 'input_FR', 'input_FR']),
                                     (['capture_MONO'], ['input_MONO', 'input_MONO']),
                                     (['capture_AUX0'], ['input_FL'])):
        audio = Audio(); audio.dsp_ports = dsp_ports; audio.capture_ports = capture_ports
        try: m.reconcile(audio, Path(temporary) / 'both.json')
        except RuntimeError as error: assert 'must be ready' in str(error), error
        else: raise AssertionError('an ambiguous microphone graph was mapped: %r %r' % (dsp_ports, capture_ports))
        assert audio.default == DSP and not audio.existing
print('ok - the DSP microphone is mapped from its AUX0 or MONO port, onto stereo or negotiated MONO capture')

# Only an AppleJ Mic standard card (linux 7.3+ AppleJ<chassis>Mic), or a legacy
# HPAI/AOP card, named in asahi-audio's rules counts as an array; a desktop,
# K-series, speaker-only, or USB card is none, nor is a card only covered by a
# wildcard rule. The J716 uses Mic from aurora12, HPAI before that and AOP during bring-up.
with tempfile.TemporaryDirectory() as temporary:
    cards = Path(temporary) / 'cards'; conf = Path(temporary) / 'conf.d'; conf.mkdir()
    rules = (
        '{ api.alsa.path = "~hw:Apple[JK][0-9][0-9][0-9][a-z]?Mic,0" }\n'
        '{ api.alsa.path = "~hw:AppleJ[0-9][0-9][0-9][a-z]?HPAI,0" }\n'
        '{ api.alsa.path = "~hw:AppleJ[0-9][0-9][0-9][a-z]?AOP,1" }\n'
        '{ api.alsa.path = "hw:AppleJ416Mic,0" }\n'
        '{ api.alsa.path = "hw:AppleJ604Mic,0" }\n'
        '{ api.alsa.path = "hw:AppleJ616Mic,0" }\n'
        '{ api.alsa.path = "hw:AppleJ700Mic,0" }\n'
        '{ api.alsa.path = "hw:AppleJ714Mic,0" }\n'
        '{ api.alsa.path = "hw:AppleJ716Mic,0" }\n'
        '{ api.alsa.path = "hw:AppleK114Mic,0" }\n'
        '{ api.alsa.path = "hw:AppleJ416HPAI,0" }\n'
        '{ api.alsa.path = "hw:AppleJ604HPAI,0" }\n'
        '{ api.alsa.path = "hw:AppleJ716HPAI,0" }\n'
        '{ api.alsa.path = "hw:AppleJ700AOP,1" }\n'
        '{ api.alsa.path = "hw:AppleJ714AOP,1" }\n'
        '{ api.alsa.path = "hw:AppleJ716AOP,0" }\n'
        '{ api.alsa.path = "hw:AppleJ716,1" }\n'
    )
    (conf / '99-asahi.conf').write_text(rules)
    with mock.patch.object(m, 'ASOUND_CARDS', cards), mock.patch.object(m, 'WIREPLUMBER_CONF', conf):
        assert not m.Audio().array(), 'a missing cards file is no array'
        for text, expected in ((' 0 [AppleJ416Mic   ]: aop_audio - MacBook Pro Microphones\n 1 [AppleJ416      ]: macaudio - MacBook Pro J416\n', True),
                               (' 0 [AppleJ604Mic   ]: aop_audio - MacBook Pro Microphones\n 1 [AppleJ604      ]: macaudio - MacBook Pro J604\n', True),
                               (' 0 [AppleJ616Mic   ]: aop_audio - MacBook Pro Microphones\n', True),
                               (' 0 [AppleJ700Mic   ]: t8140_aop_audio - MacBook Neo Microphones\n', True),
                               (' 0 [AppleJ714Mic   ]: aop_audio - MacBook Pro Microphones\n', True),
                               (' 0 [AppleJ416HPAI  ]: aop_audio - MacBook Pro J416 HPAI\n 1 [AppleJ416      ]: macaudio - MacBook Pro J416\n', True),
                               (' 0 [AppleJ604HPAI  ]: aop_audio - MacBook Pro J604 HPAI\n', True),
                               (' 0 [AppleJ700AOP   ]: t8140_aop_audio - MacBook Neo J700 AOP\n', True),
                               (' 0 [AppleJ714AOP   ]: t8140_aop_audio - MacBook Pro J714 AOP\n', True),
                               (' 0 [AppleJ716AOP   ]: t8140_aop_audio - MacBook Pro J716 AOP\n 1 [AppleJ716      ]: macaudio - MacBook Pro J716\n', True),
                               (' 0 [AppleJ716HPAI  ]: aop_audio - MacBook Pro J716 HPAI\n 1 [AppleJ716      ]: macaudio - MacBook Pro J716\n', True),
                               (' 0 [AppleJ716Mic   ]: macaudio - MacBook Pro J716 Mic\n 1 [AppleJ716      ]: macaudio - MacBook Pro J716\n', True),
                               (' 0 [AppleJ716      ]: macaudio - MacBook Pro J716\n', False),
                               (' 0 [AppleJ274Mic   ]: aop_audio - Mac mini Microphones\n', False),
                               (' 0 [AppleJ623Mic   ]: aop_audio - iMac Microphones\n', False),
                               (' 0 [AppleK114Mic   ]: aop_audio - MacBook Pro Microphones\n', False),
                               (' 0 [AppleK116Mic   ]: aop_audio - MacBook Pro Microphones\n', False),
                               (' 0 [AppleX999Mic   ]: aop_audio - unknown letter\n', False),
                               (' 0 [AppleJ274HPAI  ]: aop_audio - Mac mini J274 HPAI\n', False),
                               (' 0 [AppleJ274      ]: macaudio - Mac mini J274\n 1 [Device         ]: USB-Audio - USB Audio Device\n', False)):
            cards.write_text(text)
            assert m.Audio().array() is expected, text
        # A kernel/userspace mismatch stays negative until both agree on the card id.
        (conf / '99-asahi.conf').write_text('{ api.alsa.path = "hw:AppleJ604HPAI,0" }\n')
        cards.write_text(' 0 [AppleJ604Mic   ]: aop_audio - MacBook Pro Microphones\n')
        assert not m.Audio().array(), 'AppleJ604Mic without a Mic DSP rule is no array'
        (conf / '99-asahi.conf').write_text('{ api.alsa.path = "hw:AppleJ604Mic,0" }\n')
        cards.write_text(' 0 [AppleJ604HPAI  ]: aop_audio - MacBook Pro J604 HPAI\n')
        assert not m.Audio().array(), 'AppleJ604HPAI without an HPAI DSP rule is no array'
        for text in (' 0 [AppleJ416Mic   ]: aop_audio - MacBook Pro Microphones\n',
                     ' 0 [AppleJ416HPAI  ]: aop_audio - MacBook Pro J416 HPAI\n'):
            cards.write_text(text)
            with mock.patch.object(m, 'WIREPLUMBER_CONF', Path(temporary) / 'absent'):
                assert not m.Audio().array(), 'without asahi-audio rules there is no DSP microphone to expect'
        # End-to-end post-update repair uses the real array() check on AppleJ<chassis>Mic.
        (conf / '99-asahi.conf').write_text(rules)
        class RealArrayAudio(Audio):
            array = m.Audio.array
        for text, expected_restarts in ((' 0 [AppleJ604Mic   ]: aop_audio - MacBook Pro Microphones\n', 1),
                                        (' 0 [AppleJ623Mic   ]: aop_audio - iMac Microphones\n', 0)):
            cards.write_text(text)
            m.installed.update(pending=True, retry_at=None, record=None, signature=None)
            m.recheck['at'] = None; m.outage.update(since=None, notified=False, repaired=False); m.lid['closed'] = False
            m.seen_dsp.update(wp=False, was_default_audible=False)
            m.restored.update(instance=None, record=None); m.probed['pending'] = False
            m.wp_upgrade.update(record=None, loaded=False, done=False, retry_at=None, signature=None)
            m.mapping_index['value'] = None
            audio = RealArrayAudio(); audio.no_dsp = True
            try: m.reconcile(audio, Path(temporary) / 'std.json')
            except m.Deferred: pass
            assert audio.restarts == expected_restarts and not m.installed['pending'], (text, audio.restarts)
print('ok - array() matches AppleJ<chassis>Mic and legacy HPAI/AOP cards with literal DSP rules, ignoring desktops, K-series, and wildcard-only rules')

# An update that adds what the DSP graph lacked (triforce-lv2) brings no audio
# event: once the update ends, a missing DSP with an array present restarts
# WirePlumber once, through the watchdog, whatever the repair interval.
def reset():
    m.installed.update(pending=False, retry_at=None, record=None, signature=None); m.recheck['at'] = None
    m.outage.update(since=None, notified=False, repaired=False); m.lid['closed'] = False
    m.seen_dsp.update(wp=False, was_default_audible=False)
    m.restored.update(instance=None, record=None); m.probed['pending'] = False
    m.wp_upgrade.update(record=None, loaded=False, done=False, retry_at=None, signature=None)
    m.mapping_index['value'] = None
with tempfile.TemporaryDirectory() as temporary:
    directory = Path(temporary)
    lv2 = directory / 'lv2'; (lv2 / 'lsp-plugins.lv2').mkdir(parents=True)
    os.utime(lv2 / 'lsp-plugins.lv2', ns=(10**18, 10**18)); os.utime(lv2, ns=(10**18, 10**18))
    lock = directory / 'db.lck'; pacman = [False]
    record = directory / 'run/omarchy-asahi-mic.installed'
    def watcher(): return m.Installed(record, paths=(lv2, directory / 'absent'), lock=lock, running=lambda: pacman[0])
    # A first start (no record: the first run after an update, or a login)
    # looks once, FIRST_LOOK later; a DSP present by then needs nothing.
    reset()
    with mock.patch.object(m.time, 'monotonic', return_value=500.0):
        watched = watcher()
        assert m.installed['pending'] and m.installed['retry_at'] == 530.0 and m.outage_due() == 30.0, 'a first start looks once, later'
        audio = Audio(); m.reconcile(audio, directory / 'first.json')
        assert audio.restarts == 0 and not m.installed['pending'] and not json.loads(record.read_text())['pending'], 'a present DSP ends the first look'
    assert record.exists() and not watched.changed() and not m.installed['pending'], 'an unchanged tree is no update'
    lock.touch(); pacman[0] = True
    (lv2 / 'triforce.lv2').mkdir()
    assert not watched.changed() and not m.installed['pending'], 'nothing happens while pacman holds the database'
    pacman[0] = False
    assert watched.changed() and m.installed['pending'] and not watched.changed(), 'a finished update wakes one pass'
    # A watcher that reloads before the pending repair ran keeps it.
    retry = m.installed['retry_at']
    reset(); reloaded = watcher()
    assert m.installed['pending'] and m.installed['retry_at'] == retry and not reloaded.changed(), 'a reloaded watcher keeps the pending repair, and the change is not seen twice'
    m.record_installed(False)
    reset(); watcher()
    assert not m.installed['pending'], 'a repair that ran is not run again after a reload'
    os.utime(lv2 / 'lsp-plugins.lv2', ns=(2 * 10**18, 2 * 10**18))
    assert watcher().changed(), 'a changed plugin bundle counts too'
    record.write_text('not json'); reset()
    assert not watcher().changed() and m.installed['pending'] and m.installed['retry_at'] is not None, 'a damaged record starts from the current tree, with a first look'
    m.record_installed(False)
    with mock.patch.object(Path, 'iterdir', side_effect=PermissionError('denied')):
        assert watched.signature() is None and not watched.changed(), 'an unreadable directory changes nothing'
    reset()
    def pass_(audio):
        try: m.reconcile(audio, directory / 'state.json')
        except m.Deferred: pass
    stamp = directory / 'repaired'; stamp.write_text(repr(time.monotonic()))
    audio = Audio(); audio.no_dsp = True; audio.stamp = stamp
    m.installed['pending'] = True; pass_(audio)
    assert audio.restarts == 1 and not m.installed['pending'] and not audio.notices, 'the update restarts WirePlumber once, inside the interval'
    pass_(audio)
    assert audio.restarts == 1, 'and only once'
    # A closed lid keeps the update's restart pending until the lid has been
    # found open twice.
    reset(); audio = Audio(); audio.no_dsp = True; audio.lid = True
    m.installed['pending'] = True; pass_(audio)
    assert audio.restarts == 0 and m.installed['pending'] and m.installed['retry_at'] is not None, 'no restart under a closed lid'
    audio.lid = False; due = m.installed['retry_at']
    with mock.patch.object(m.time, 'monotonic', return_value=due - 1):
        pass_(audio)
    assert m.installed['retry_at'] > due, 'the first pass after it opens, even an early one, waits again'
    with mock.patch.object(m.time, 'monotonic', return_value=due):
        pass_(audio)
    assert audio.restarts == 0 and m.installed['pending'], 'so the old deadline restarts nothing'
    with mock.patch.object(m.time, 'monotonic', return_value=m.installed['retry_at']):
        pass_(audio)
    assert audio.restarts == 1 and not m.installed['pending'], 'the restart follows once the lid stays open'
    for name, setup in (('a Mac without a microphone array', lambda audio: setattr(audio, 'has_array', False)),
                        ('a card the user switched off', lambda audio: audio.cards[0].update(active_profile='off'))):
        reset(); audio = Audio(); audio.no_dsp = True; setup(audio)
        m.installed['pending'] = True; pass_(audio)
        assert audio.restarts == 0 and not m.installed['pending'], name + ' is left alone'
    reset(); audio = Audio()
    m.installed['pending'] = True; m.reconcile(audio, directory / 'present.json')
    assert audio.restarts == 0 and not m.installed['pending'], 'a present DSP needs no restart'
    class Scripted(Audio):
        def __init__(self, codes, **options): super().__init__(**options); self.codes = list(codes)
        def restart_session_manager(self, reason): self.restarts += 1; return self.codes.pop(0)
    # A deferred restart keeps the repair pending, is asked again in half a
    # minute and not sooner, and keeps an overdue outage from restarting too.
    reset(); m.installed['record'] = record
    audio = Scripted([m.DEFERRED, 0], existing=True); audio.no_dsp = True; audio.stamp = directory / 'outage'
    with mock.patch.object(m.time, 'monotonic', return_value=1000.0):
        pass_(audio)
    m.record_installed(True)
    with mock.patch.object(m.time, 'monotonic', return_value=1000.0 + m.OUTAGE_GRACE):
        pass_(audio)
        assert audio.restarts == 1 and m.installed['pending'] and not audio.notices, 'one deferred restart, no outage repair in the same pass'
        assert json.loads(record.read_text())['pending'], 'the pending repair is recorded'
        assert m.outage_due() == 30.0, m.outage_due()
    with mock.patch.object(m.time, 'monotonic', return_value=1000.0 + m.OUTAGE_GRACE + 10):
        pass_(audio)
        assert audio.restarts == 1 and not audio.notices, 'an event before the retry asks nothing and keeps the notice back'
    with mock.patch.object(m.time, 'monotonic', return_value=1000.0 + m.OUTAGE_GRACE + 30):
        pass_(audio)
        assert audio.restarts == 2 and not m.installed['pending'] and m.outage['repaired'] and not audio.notices, 'the retry restarts once and counts as the outage repair'
        assert not json.loads(record.read_text())['pending']
    reset()
    # The update that brought the missing plugin also replaced the mapper: its
    # first run has no record, finds the DSP missing and restarts once, later.
    reset(); record.unlink()
    audio = Audio(); audio.no_dsp = True
    with mock.patch.object(m.time, 'monotonic', return_value=700.0):
        watcher(); pass_(audio)
        assert audio.restarts == 0 and m.installed['pending'], 'not at once: WirePlumber may still be starting'
    with mock.patch.object(m.time, 'monotonic', return_value=730.0):
        pass_(audio)
        assert audio.restarts == 1 and not m.installed['pending'], 'one restart once the first look is due'
    # A new runtime directory (the next login) looks once again, by design:
    # a microphone still missing 30 s into a session gets one restart.
    reset(); record.unlink()
    with mock.patch.object(m.time, 'monotonic', return_value=900.0):
        watcher(); pass_(audio)
    with mock.patch.object(m.time, 'monotonic', return_value=930.0):
        pass_(audio); pass_(audio)
        assert audio.restarts == 2 and not m.installed['pending'], 'once per session start'
    reset()
    # A pending repair waits for a later pacman transaction to end, and a
    # deferred one keeps its retry time across a reload of the watcher.
    reset(); m.installed.update(record=record, signature='')
    audio = Scripted([m.DEFERRED, 0]); audio.no_dsp = True; audio.busy = True
    m.record_installed(True)
    with mock.patch.object(m.time, 'monotonic', return_value=100.0):
        pass_(audio)
        assert audio.restarts == 0 and m.installed['pending'] and m.outage_due() == 5.0, 'no restart while pacman runs'
    audio.busy = False
    with mock.patch.object(m.time, 'monotonic', return_value=103.0):
        pass_(audio)
        assert audio.restarts == 0, 'nor before the retry time'
    with mock.patch.object(m.time, 'monotonic', return_value=105.0):
        pass_(audio)
        assert audio.restarts == 1 and m.installed['pending'] and json.loads(record.read_text())['retry_at'] == 135.0
    reset()
    with mock.patch.object(m.time, 'monotonic', return_value=106.0):
        watcher()
        assert m.installed['pending'] and m.installed['retry_at'] == 135.0 and m.outage_due() == 29.0, 'a reloaded watcher keeps the retry time'
        pass_(audio)
        assert audio.restarts == 1, 'an early event after a reload asks nothing'
        (lv2 / 'another.lv2').mkdir()
        assert watcher().changed() and m.installed['retry_at'] == 135.0, 'a later change keeps the deferred retry time'
        pass_(audio)
        assert audio.restarts == 1, 'and asks nothing before it'
    with mock.patch.object(m.time, 'monotonic', return_value=135.0):
        pass_(audio)
        assert audio.restarts == 2 and not m.installed['pending'] and not json.loads(record.read_text())['pending']
    reset()
    # The watcher asks changed() on its poll schedule and runs a full pass.
    calls = []
    def changed(): calls.append(1); return len(calls) == 2
    sub = m.Subscription(command=['sleep', '30'], backstop=600.0, changed=changed, poll=0.05)
    sub.start(); sub.confirm = None
    assert sub.wait() is False and len(calls) == 2, 'a changed install wakes a full pass'
    sub.stop()
print('ok - an update that changes the audio plugins restarts WirePlumber once when the DSP microphone is missing')
# The lid state comes from logind's LidClosed; a failed query counts as open.
with tempfile.TemporaryDirectory() as temporary:
    busctl = Path(temporary) / 'busctl'
    query = 'get-property org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager LidClosed'
    for answer, expected in (('echo "b true"', True), ('echo "b false"', False), ('exit 1', False)):
        busctl.write_text('#!/bin/bash\n[[ "$*" == "%s" ]] || exit 2\n%s\n' % (query, answer)); busctl.chmod(0o755)
        with mock.patch.dict(os.environ, PATH=temporary + os.pathsep + os.environ['PATH']):
            assert m.Audio().lid_closed() is expected, answer
print('ok - the lid state comes from logind, and a failed query counts as open')
# WirePlumber-hosted in-daemon loopback (#316): keeps the mono DSP hidden,
# exposes it only during #505/#99 fallback, avoids the muted-default trap,
# retires legacy modules, and recovers DSP outages cleanly.
with tempfile.TemporaryDirectory() as temporary:
    directory = Path(temporary)
    def wp_state_path(name): return directory / (name + '.json')
    class WpAudio(Audio):
        def __init__(self, default=m.MAPPING, exposed=False, linked=True, loopback=True, generation=1, group='loopback-1000-1', index=655):
            super().__init__(existing=False, default=default)
            self.wp_dsp = DSP
            self.wp_exposed = exposed
            self.wp_linked = linked
            self.wp_loopback = loopback
            self.wp_generation = generation
            self.wp_group = group
            self.wp_index = index
            self.wp_mapping = dict(
                obj(m.MAPPING, 65536, False),
                index=index,
                properties={
                    m.OWNER: m.WP_OWNER,
                    'omarchy.asahi-mic.master': DSP,
                    'omarchy.asahi-mic.generation': str(generation),
                    'node.group': group,
                    'object.serial': str(index),
                },
            )
            self.wp_present = True
            self.extra_sources = [dict(name='usb-mic', ports=[], active_port=None, monitor_source='',
                                       properties={'priority.session': '5', 'device.class': 'sound'}, volume={}, mute=False),
                                  dict(name='alsa_input.platform-sound.HiFi__Headset__source', ports=[], active_port=None, monitor_source='',
                                       properties={'priority.session': '1', 'device.class': 'sound'}, volume={}, mute=False)]
            self.expose_calls = []
            self.extra_links = []
            self.remap_module = None
            self.remap_source = None
        def set_dsp_exposed(self, expose):
            self.expose_calls.append(expose)
            self.wp_exposed = bool(expose)
        def objects(self, kind):
            if self.fail_query: raise RuntimeError('live Pulse query failed')
            if kind == 'sources':
                items = []
                if not self.no_dsp and self.wp_exposed:
                    items.append(obj(self.wp_dsp, 45875, False))
                items.extend(copy.deepcopy(self.extra_sources))
                if self.wp_present and not self.no_dsp:
                    items.append(copy.deepcopy(self.wp_mapping))
                if self.remap_source is not None:
                    items.append(copy.deepcopy(self.remap_source))
                if self.legacy:
                    items.append(copy.deepcopy(self.legacy[1]))
                return items
            if kind == 'sinks':
                return [obj('speakers')] + ([copy.deepcopy(self.legacy[0])] if self.legacy else [])
            if kind == 'cards':
                return copy.deepcopy(self.cards)
            raise AssertionError(kind)
        def modules(self):
            return [mod for mod in (self.remap_module, self.module, LEGACY_MODULE if self.legacy else None) if mod]
        def graph(self):
            if self.fail_graph: raise RuntimeError('live graph query failed')
            meta = []
            if not self.no_dsp:
                meta.append(dict(
                    subject=0,
                    key=m.DSP_META,
                    type='Spa:String:JSON',
                    value=dict(
                        name=self.wp_dsp,
                        exposed=self.wp_exposed,
                        loopback=self.wp_loopback,
                        linked=self.wp_linked,
                        generation=self.wp_generation,
                    ),
                ))
            items = [dict(id=41, type='PipeWire:Interface:Metadata', props={'metadata.name': 'default'}, metadata=meta)]
            items.extend(copy.deepcopy(self.extra_links))
            return items
        def run(self, *args):
            self.calls.append(args)
            if args[0] == 'pw-link' and args[1] == '-d':
                self.extra_links = [l for l in self.extra_links if str(l['id']) != args[2]]
                return ''
            assert args[0] == 'pactl', args
            cmd = args[1]
            if cmd == 'get-default-source': return self.default
            if cmd == 'set-default-source':
                if args[2] == self.wp_dsp and not self.wp_exposed:
                    raise RuntimeError('pactl set-default-source: Failure: No such entity')
                self.default = args[2]; return ''
            if cmd == 'unload-module':
                if self.remap_module and args[2] == self.remap_module['index']:
                    self.remap_module = None; self.remap_source = None; return ''
                if self.module and args[2] == self.module['index']:
                    self.module = None; self.remap_source = None; return ''
                if self.legacy and args[2] == LEGACY_MODULE['index']:
                    self.legacy = None; return ''
                raise AssertionError(args)
            if cmd == 'set-source-volume':
                assert args[2] == m.MAPPING
                self.wp_mapping['volume'] = {str(i): {'value': int(v)} for i, v in enumerate(args[3:])}; return ''
            if cmd == 'set-source-mute':
                assert args[2] == m.MAPPING
                self.wp_mapping['mute'] = args[3] == '1'; return ''
            raise AssertionError(args)

    # 1. Normal WirePlumber mode: single built-in mic, DSP hidden, gain restored once
    # per loopback instance (and survives watcher reload), re-restored after WP restart.
    reset(); record = directory / 'wp.restored'; m.restored['record'] = record
    saved = wp_state_path('wp-gain')
    saved.write_text(json.dumps({'source': {'volume': [27525, 27525], 'mute': False}}))
    checked = set()
    audio = WpAudio()
    m.reconcile(audio, saved, checked=checked)
    assert audio.default == m.MAPPING and not audio.wp_exposed and not audio.expose_calls
    assert m.gain(audio.wp_mapping) == {'volume': [27525, 27525], 'mute': False}
    assert audio.probes == [m.MAPPING] and audio.routes == 1
    assert m.mapping_index['value'] == '655' and record.exists()
    # User changes live volume: repeat pass and watcher reload must keep user's volume.
    audio.wp_mapping['volume'] = {'front-left': {'value': 49152}, 'front-right': {'value': 49152}}
    m.reconcile(audio, saved, checked=checked)
    assert m.gain(audio.wp_mapping) == {'volume': [49152, 49152], 'mute': False}
    assert audio.probes == [m.MAPPING] and audio.routes == 1
    assert json.loads(saved.read_text()) == {'source': {'volume': [49152, 49152], 'mute': False}}
    # Simulated in-place watcher reload (in-memory state cleared, runtime record kept).
    m.restored['instance'] = None
    m.reconcile(audio, saved, checked=checked)
    assert not any(call[1] == 'set-source-volume' for call in audio.calls[-4:]), 'reload must not re-apply gain'
    # WirePlumber restart produces a new node.group even if serial/index recycles.
    audio2 = WpAudio(group='loopback-2000-1', index=655)
    m.reconcile(audio2, saved, checked=checked)
    assert m.gain(audio2.wp_mapping) == {'volume': [49152, 49152], 'mute': False}
    assert audio2.probes == [m.MAPPING], 'rebuilt WirePlumber loopback must be probed fresh'

    # 2. Muted persistence + unmute triggers recheck; never forces default from DSP onto muted stereo (#316).
    reset(); m.restored['record'] = directory / 'wp-mute.restored'
    saved = wp_state_path('wp-mute')
    saved.write_text(json.dumps({'source': {'volume': [27525, 27525], 'mute': True}}))
    checked = set()
    audio = WpAudio(default=m.MAPPING)
    m.reconcile(audio, saved, checked=checked)
    assert audio.default == m.MAPPING and audio.wp_mapping['mute'] is True
    assert not audio.probes and not audio.routes and m.probed['pending'] is True
    assert not audio.wp_exposed
    # Unmuting wakes save_state(), which schedules an immediate full recheck.
    audio.wp_mapping['mute'] = False
    m.recheck['at'] = None
    m.reconcile(audio, saved, save_only=True, checked=checked)
    assert m.recheck['at'] is not None, 'unmuting an unprobed mapping must schedule a probe'
    m.recheck['at'] = None
    m.reconcile(audio, saved, checked=checked)
    assert audio.probes == [m.MAPPING] and audio.routes == 1 and m.probed['pending'] is False
    # Exposed DSP fallback with a muted stereo mapping stays on DSP (no muted-default trap).
    reset(); m.restored['record'] = directory / 'wp-trap.restored'
    saved = wp_state_path('wp-trap')
    saved.write_text(json.dumps({'source': {'volume': [27525, 27525], 'mute': True}}))
    audio = WpAudio(default=DSP, exposed=True)
    m.reconcile(audio, saved)
    assert audio.default == DSP and audio.wp_exposed and not audio.probes and m.probed['pending'] is True
    # Mid-probe mute while DSP is default also keeps DSP.
    audio.wp_mapping['mute'] = False
    original_signal = audio.signal
    audio.signal = lambda src: (audio.wp_mapping.update(mute=True), False)[1]
    m.reconcile(audio, saved)
    assert audio.default == DSP and audio.wp_exposed and m.probed['pending'] is True
    # Once unmuted and carrying live signal, default moves back to omarchy_asahi_mic and DSP hides again.
    audio.wp_mapping['mute'] = False; audio.signal = original_signal
    m.reconcile(audio, saved)
    assert audio.default == m.MAPPING and not audio.wp_exposed and audio.expose_calls[-1] is False

    # 3. #505 silent-mapping fallback exposes DSP dynamically, then hides it on recovery or alternate mic.
    reset(); m.restored['record'] = directory / 'wp-505.restored'
    saved = wp_state_path('wp-505')
    checked = set()
    audio = WpAudio(default=m.MAPPING)
    audio.carries_signal = False
    try: m.reconcile(audio, saved, checked=checked)
    except RuntimeError as error: assert 'no signal' in str(error), error
    else: raise AssertionError('silent WP mapping must report error')
    assert audio.default == DSP and audio.wp_exposed and audio.expose_calls == [True]
    # While user switches to USB mic, exposed DSP is hidden again and USB mic stays default.
    audio.default = 'usb-mic'
    m.reconcile(audio, saved, checked=checked)
    assert audio.default == 'usb-mic' and not audio.wp_exposed and audio.expose_calls == [True, False]
    # Inconclusive probe (None): if user reselected MAPPING, hide inactive DSP and schedule retry;
    # inverse: if DSP remains the selected fallback, keep DSP exposed and schedule retry.
    audio.default = m.MAPPING; audio.wp_exposed = True; audio.carries_signal = None; m.recheck['at'] = None
    try: m.reconcile(audio, saved, checked=checked)
    except RuntimeError as error: assert 'Could not sample' in str(error), error
    else: raise AssertionError('inconclusive probe must report error')
    assert audio.default == m.MAPPING and not audio.wp_exposed and audio.expose_calls[-1] is False and m.recheck['at'] is not None
    audio.default = DSP; audio.wp_exposed = True; audio.carries_signal = None; m.recheck['at'] = None
    try: m.reconcile(audio, saved, checked=checked)
    except RuntimeError as error: assert 'Could not sample' in str(error), error
    else: raise AssertionError('inconclusive probe must report error')
    assert audio.default == DSP and audio.wp_exposed and m.recheck['at'] is not None
    # Back on exposed DSP, once mapping recovers, default returns to MAPPING and DSP re-hides.
    audio.default = DSP; audio.wp_exposed = True; audio.carries_signal = True
    m.reconcile(audio, saved, checked=checked)
    assert audio.default == m.MAPPING and not audio.wp_exposed and audio.expose_calls[-1] is False
    # Mute arriving during post-probe graph validation (silent, inconclusive, or live probe)
    # hides inactive DSP, marks probe pending, and unmuting via save_state schedules recovery.
    for start_default in (m.MAPPING, DSP):
        for signal_result in (False, None, True):
            reset(); m.restored['record'] = directory / ('wp-post-probe-mute-' + start_default + '-' + str(signal_result) + '.restored')
            saved = wp_state_path('wp-post-probe-mute-' + start_default + '-' + str(signal_result))
            audio = WpAudio(default=start_default, exposed=True); audio.carries_signal = signal_result
            original_graph = audio.graph
            def mute_on_post_probe_graph(audio=audio, original_graph=original_graph):
                if audio.probes: audio.wp_mapping['mute'] = True
                return original_graph()
            audio.graph = mute_on_post_probe_graph
            m.reconcile(audio, saved)
            assert audio.default == start_default and m.probed['pending'] is True, (start_default, signal_result)
            assert audio.wp_exposed == (start_default == DSP) and json.loads(saved.read_text())['source']['mute'] is True
            audio.wp_mapping['mute'] = False; m.recheck['at'] = None
            m.reconcile(audio, saved, save_only=True)
            assert m.recheck['at'] is not None, ('unmuting after WP post-probe mute must schedule recovery', start_default, signal_result)
            # Legacy equivalent for the same post-probe mute timings.
            reset(); saved = wp_state_path('legacy-post-probe-mute-' + start_default + '-' + str(signal_result))
            audio = Audio(True, start_default); audio.linked = {90: (21, 'existing'), 91: (22, 'existing')}
            audio.mapping = obj(m.MAPPING, 65536, False); audio.carries_signal = signal_result
            original_graph = audio.graph
            def mute_on_legacy_graph(audio=audio, original_graph=original_graph):
                if audio.probes: audio.mapping['mute'] = True
                return original_graph()
            audio.graph = mute_on_legacy_graph
            m.reconcile(audio, saved)
            assert audio.default == start_default and m.probed['pending'] is True, ('legacy', start_default, signal_result)
            audio.mapping['mute'] = False; m.recheck['at'] = None
            m.reconcile(audio, saved, save_only=True)
            assert m.recheck['at'] is not None, ('unmuting after legacy post-probe mute must schedule recovery', start_default, signal_result)
    # Selection validates mapping audibility and fallback/DSP mute from one atomic source snapshot.
    for target in ('dsp-mute-stereo', 'usb-mute-claim'):
        for mode in ('wp', 'legacy'):
            reset(); m.restored['record'] = directory / (mode + '-atomic-select-' + target + '.restored')
            saved = wp_state_path(mode + '-atomic-select-' + target)
            if mode == 'wp':
                audio = WpAudio(default=DSP, exposed=True) if target == 'dsp-mute-stereo' else WpAudio(default='usb-mic')
            else:
                audio = Audio(True, DSP) if target == 'dsp-mute-stereo' else LostDsp(True, 'usb-mic')
                audio.linked = {90: (21, 'existing'), 91: (22, 'existing')}
                audio.mapping = obj(m.MAPPING, 65536, False)
                if target == 'usb-mute-claim': audio.inputs = [dict(usb)]
            if target == 'usb-mute-claim': m.fallback_path(saved).write_text('usb-mic')
            original_run = audio.run; original_objects = audio.objects
            seen_final_default = [False]; armed = [False]
            def track_final_default(*args, audio=audio, original_run=original_run, seen_final_default=seen_final_default):
                if args == ('pactl', 'get-default-source') and audio.probes: seen_final_default[0] = True
                return original_run(*args)
            def flip_on_select_snapshot(kind, audio=audio, original_objects=original_objects, seen_final_default=seen_final_default, armed=armed, target=target, mode=mode):
                if kind == 'sources' and seen_final_default[0] and not armed[0]:
                    armed[0] = True
                    if target == 'dsp-mute-stereo':
                        (audio.wp_mapping if mode == 'wp' else audio.mapping)['mute'] = True
                    else:
                        (audio.extra_sources[0] if mode == 'wp' else audio.inputs[0])['mute'] = True
                return original_objects(kind)
            audio.run = track_final_default; audio.objects = flip_on_select_snapshot
            m.reconcile(audio, saved)
            assert armed[0], (mode, target)
            if target == 'dsp-mute-stereo':
                assert audio.default == DSP and m.probed['pending'] is True, (mode, target)
            else:
                assert audio.default == 'usb-mic' and m.claim(saved) == 'usb-mic', (mode, target)
    # Late mute during the final get-default-source after an unsuccessful probe (False/None)
    # with DSP selected still marks probe pending so unmuting schedules recovery in both modes.
    for mode in ('wp', 'legacy'):
        for signal_result in (False, None):
            reset(); m.restored['record'] = directory / (mode + '-late-mute-' + str(signal_result) + '.restored')
            saved = wp_state_path(mode + '-late-mute-' + str(signal_result))
            if mode == 'wp':
                audio = WpAudio(default=DSP, exposed=True)
            else:
                audio = Audio(True, DSP); audio.linked = {90: (21, 'existing'), 91: (22, 'existing')}
                audio.mapping = obj(m.MAPPING, 65536, False)
            audio.carries_signal = signal_result
            original_run = audio.run
            def mute_on_final_default(*args, audio=audio, original_run=original_run, mode=mode):
                if args == ('pactl', 'get-default-source') and audio.probes:
                    (audio.wp_mapping if mode == 'wp' else audio.mapping)['mute'] = True
                return original_run(*args)
            audio.run = mute_on_final_default
            m.reconcile(audio, saved)
            assert audio.default == DSP and m.probed['pending'] is True, (mode, signal_result)
            (audio.wp_mapping if mode == 'wp' else audio.mapping)['mute'] = False
            m.recheck['at'] = None
            m.reconcile(audio, saved, save_only=True)
            assert m.recheck['at'] is not None, ('unmuting after late mute must schedule recovery', mode, signal_result)

    # 4. #99 misroute exposes DSP and marks misrouted so subsequent passes do not flip back.
    reset(); m.restored['record'] = directory / 'wp-99.restored'
    saved = wp_state_path('wp-99')
    checked = set()
    audio = WpAudio(default=m.MAPPING)
    audio.feeds = {'audio_effect.j416-convolver.monitor'}
    try: m.reconcile(audio, saved, checked=checked)
    except RuntimeError as error: assert 'reach audio_effect.j416-convolver.monitor' in str(error), error
    else: raise AssertionError('misrouted WP mapping must report error')
    assert audio.default == DSP and audio.wp_exposed
    m.reconcile(audio, saved, checked=checked)
    assert audio.default == DSP and audio.wp_exposed and audio.routes == 1

    # 5. Headset / USB mic guard in WirePlumber mode.
    for other_mic in ('usb-mic', 'alsa_input.platform-sound.HiFi__Headset__source'):
        reset(); m.restored['record'] = directory / ('wp-guard-' + other_mic + '.restored')
        audio = WpAudio(default=other_mic)
        m.reconcile(audio, wp_state_path('wp-guard-' + other_mic))
        assert audio.default == other_mic and not audio.probes and not audio.routes and not audio.wp_exposed

    # 6. Foreign source refusal & unlinked loopback fallback exposure, recovery, and saved-mute preservation.
    reset(); m.restored['record'] = directory / 'wp-foreign.restored'
    audio = WpAudio()
    audio.wp_mapping['properties'] = {}
    try: m.reconcile(audio, wp_state_path('wp-foreign'))
    except RuntimeError as error: assert 'does not own' in str(error), error
    else: raise AssertionError('foreign source must be rejected in WP mode')
    # Unlinked loopback with unmuted default switches default to exposed DSP and schedules repair.
    reset(); m.restored['record'] = directory / 'wp-unlinked.restored'
    saved = wp_state_path('wp-unlinked')
    saved.write_text(json.dumps({'source': {'volume': [27525, 27525], 'mute': False}}))
    audio = WpAudio(linked=False)
    try: m.reconcile(audio, saved)
    except RuntimeError as error: assert 'did not become ready' in str(error), error
    else: raise AssertionError('unlinked WP loopback must fail')
    assert audio.wp_exposed and audio.default == DSP and audio.restarts == 1
    assert m.mapping_index['value'] is None, 'unrestored loopback must not register mapping_index'
    # Unlinked loopback with saved mute: applies saved mute immediately without waiting for full linking,
    # save-only must NOT clobber saved mute/volume, DSP stays hidden, default must not unmute onto DSP.
    reset(); m.restored['record'] = directory / 'wp-unlinked-mute.restored'
    saved = wp_state_path('wp-unlinked-mute')
    saved.write_text(json.dumps({'source': {'volume': [27525, 27525], 'mute': True}}))
    audio = WpAudio(linked=False)
    try: m.reconcile(audio, saved)
    except RuntimeError as error: assert 'did not become ready' in str(error), error
    else: raise AssertionError('unlinked WP loopback must fail')
    assert audio.wp_mapping['mute'] is True, 'unlinked/partially-linked WP source with saved mute must be muted immediately'
    assert audio.default == m.MAPPING and not audio.wp_exposed and m.mapping_index['value'] is None
    m.reconcile(audio, saved, save_only=True)
    assert json.loads(saved.read_text()) == {'source': {'volume': [27525, 27525], 'mute': True}}, 'unrestored loopback must not overwrite saved mute'
    assert m.recheck['at'] is not None
    # Unlinked loopback with live mute on unrestored source (even when saved mute is false), or with USB default (hidden OR exposed), hides DSP and preserves live mute.
    reset(); m.restored['record'] = directory / 'wp-unlinked-live-mute.restored'
    saved = wp_state_path('wp-unlinked-live-mute')
    saved.write_text(json.dumps({'source': {'volume': [27525, 27525], 'mute': False}}))
    audio = WpAudio(linked=False); audio.wp_mapping['mute'] = True
    try: m.reconcile(audio, saved)
    except RuntimeError: pass
    assert audio.default == m.MAPPING and not audio.wp_exposed
    assert json.loads(saved.read_text()) == {'source': {'volume': [27525, 27525], 'mute': True}}, 'live mute on unrestored unlinked source must persist without losing saved volume'
    for start_exposed in (False, True):
        reset(); m.restored['record'] = directory / ('wp-unlinked-usb-' + str(start_exposed) + '.restored')
        audio = WpAudio(default='usb-mic', exposed=start_exposed, linked=False)
        try: m.reconcile(audio, wp_state_path('wp-unlinked-usb-' + str(start_exposed)))
        except RuntimeError: pass
        assert audio.default == 'usb-mic' and not audio.wp_exposed, start_exposed
    # Zero volume (mute=False) on an unrestored source must NOT become persistent mute=True.
    reset(); m.restored['record'] = directory / 'wp-zero-vol.restored'
    saved = wp_state_path('wp-zero-vol')
    saved.write_text(json.dumps({'source': {'volume': [27525, 27525], 'mute': False}}))
    audio = WpAudio(linked=False)
    audio.wp_mapping = dict(audio.wp_mapping, volume={'front-left': {'value': 0}, 'front-right': {'value': 0}}, mute=False)
    try: m.reconcile(audio, saved)
    except RuntimeError: pass
    assert json.loads(saved.read_text()) == {'source': {'volume': [27525, 27525], 'mute': False}}, 'zero volume with mute=False must not turn into persistent mute'
    # Muting stereo during unlinked-timeout DSP exposure (whether exposure succeeds OR times out)
    # clears was_default_audible (so an intermediate DSP outage does not hand off to USB),
    # persists mute before repair, and stays muted after recovery!
    for expose_succeeded in (True, False):
        reset(); m.restored['record'] = directory / ('wp-unlinked-mid-mute-' + str(expose_succeeded) + '.restored')
        saved = wp_state_path('wp-unlinked-mid-mute-' + str(expose_succeeded))
        audio = WpAudio(default=m.MAPPING)
        m.reconcile(audio, saved)
        audio.wp_linked = False
        def mute_during_unlinked_expose(expose, expose_succeeded=expose_succeeded, audio=audio):
            audio.expose_calls.append(expose)
            audio.wp_exposed = bool(expose) and expose_succeeded
            if expose: audio.wp_mapping['mute'] = True
        audio.set_dsp_exposed = mute_during_unlinked_expose
        try: m.reconcile(audio, saved)
        except RuntimeError: pass
        assert audio.default == m.MAPPING and not audio.wp_exposed
        assert m.seen_dsp['was_default_audible'] is False, 'observed mute must clear was_default_audible'
        assert json.loads(saved.read_text())['source']['mute'] is True, ('user mute observed during unlinked exposure must be saved', expose_succeeded)
        # Intermediate DSP outage before replacement must NOT select unmuted USB!
        audio_out = WpAudio(default='headphones.monitor'); audio_out.no_dsp = True
        audio_out.extra_sources.insert(0, dict(name='headphones.monitor', ports=[], active_port=None, monitor_source='headphones',
                                               properties={'priority.session': '1000', 'device.class': 'monitor'}, volume={}, mute=False))
        try: m.reconcile(audio_out, saved)
        except m.Deferred: pass
        assert audio_out.default == 'headphones.monitor' and m.claim(saved) is None
        # Watchdog replacement brings up generation 2: recovery must keep user mute!
        audio_rec = WpAudio(default=m.MAPPING, generation=2, group='loopback-2000-1', index=657)
        m.reconcile(audio_rec, saved)
        assert audio_rec.default == m.MAPPING and audio_rec.wp_mapping['mute'] is True and not audio_rec.wp_exposed
    # Early recovery: muting an unrestored source during readiness wait (before it links!) preserves live mute across restore_gain.
    reset(); m.restored['record'] = directory / 'wp-early-mute.restored'
    saved = wp_state_path('wp-early-mute')
    saved.write_text(json.dumps({'source': {'volume': [27525, 27525], 'mute': False}}))
    audio = WpAudio(default=m.MAPPING, linked=False)
    def link_and_mute():
        audio.wp_mapping['mute'] = True
        audio.wp_linked = True
    audio.pause = link_and_mute
    m.reconcile(audio, saved)
    assert audio.wp_mapping['mute'] is True and m.gain(audio.wp_mapping) == {'volume': [27525, 27525], 'mute': True}
    # Newly healthy generation appearing during unlinked-timeout exposure must NOT be handed to DSP or restarted.
    reset(); m.restored['record'] = directory / 'wp-unlinked-healed.restored'
    saved = wp_state_path('wp-unlinked-healed')
    audio = WpAudio(default=m.MAPPING, linked=False, generation=1, index=655)
    def heal_on_expose(expose):
        audio.expose_calls.append(expose)
        audio.wp_exposed = bool(expose)
        if expose:
            audio.wp_generation = 2; audio.wp_linked = True; audio.wp_index = 656
            audio.wp_mapping = dict(obj(m.MAPPING, 65536, False), index=656, properties={
                m.OWNER: m.WP_OWNER, 'omarchy.asahi-mic.master': DSP, 'omarchy.asahi-mic.generation': '2',
                'node.group': audio.wp_group, 'object.serial': '656'})
    audio.set_dsp_exposed = heal_on_expose
    try: m.reconcile(audio, saved)
    except RuntimeError as error: assert 'changed during setup' in str(error), error
    else: raise AssertionError('generation healing during unlinked timeout must abort timeout handover')
    assert audio.default == m.MAPPING and not audio.wp_exposed and audio.restarts == 0 and m.recheck['at'] is not None
    # Healthy replacement appearing during the final get-default-source after exposure
    # (whether DSP is unmuted or muted) must also abort handover and never trap capture on muted DSP.
    for dsp_muted in (False, True):
        reset(); m.restored['record'] = directory / ('wp-unlinked-healed-default-' + str(dsp_muted) + '.restored')
        saved = wp_state_path('wp-unlinked-healed-default-' + str(dsp_muted))
        class HealedDefaultWp(WpAudio):
            def objects(self, kind):
                items = super().objects(kind)
                if kind == 'sources' and dsp_muted:
                    for item in items:
                        if item['name'] == self.wp_dsp: item['mute'] = True
                return items
        audio = HealedDefaultWp(default=m.MAPPING, linked=False, generation=1, index=655)
        original_run = audio.run; healed = [False]
        def heal_on_post_expose_default(*args, audio=audio, original_run=original_run, healed=healed):
            result = original_run(*args)
            if args == ('pactl', 'get-default-source') and audio.wp_exposed and not healed[0]:
                healed[0] = True
                audio.wp_generation = 2; audio.wp_linked = True; audio.wp_index = 656
                audio.wp_mapping = dict(obj(m.MAPPING, 65536, False), index=656, properties={
                    m.OWNER: m.WP_OWNER, 'omarchy.asahi-mic.master': DSP, 'omarchy.asahi-mic.generation': '2',
                    'node.group': audio.wp_group, 'object.serial': '656'})
            return result
        audio.run = heal_on_post_expose_default
        try: m.reconcile(audio, saved)
        except RuntimeError as error: assert 'changed during setup' in str(error), error
        else: raise AssertionError('recovery during final default query must abort handover')
        assert healed[0] and audio.default == m.MAPPING and not audio.wp_exposed and audio.restarts == 0 and m.recheck['at'] is not None, dsp_muted
        audio.run = original_run
        m.reconcile(audio, saved)
        assert audio.default == m.MAPPING and not audio.wp_exposed, dsp_muted
    # Same-generation link recovery during the final default query must never trap capture on muted DSP.
    for dsp_muted in (False, True):
        reset(); m.restored['record'] = directory / ('wp-unlinked-same-gen-' + str(dsp_muted) + '.restored')
        saved = wp_state_path('wp-unlinked-same-gen-' + str(dsp_muted))
        class SameGenHealedWp(WpAudio):
            def objects(self, kind):
                items = super().objects(kind)
                if kind == 'sources' and dsp_muted:
                    for item in items:
                        if item['name'] == self.wp_dsp: item['mute'] = True
                return items
        audio = SameGenHealedWp(default=m.MAPPING, linked=False, generation=1, index=655)
        original_run = audio.run; healed = [False]
        def link_on_post_expose_default(*args, audio=audio, original_run=original_run, healed=healed):
            result = original_run(*args)
            if args == ('pactl', 'get-default-source') and audio.wp_exposed and not healed[0]:
                healed[0] = True; audio.wp_linked = True
            return result
        audio.run = link_on_post_expose_default
        try: m.reconcile(audio, saved)
        except RuntimeError as error: assert 'changed during setup' in str(error), error
        else: raise AssertionError('same-gen link recovery must abort timeout')
        assert healed[0] and audio.restarts == 0 and m.recheck['at'] is not None, dsp_muted
        if dsp_muted:
            assert audio.default == m.MAPPING and not audio.wp_exposed
        audio.run = original_run
        m.reconcile(audio, saved)
        assert audio.default == m.MAPPING and not audio.wp_exposed, dsp_muted
    # Events during the post-exposure graph() check (healthy recovery with unmuted/muted DSP,
    # concurrent stereo mute, or selecting a muted USB mic) must never hand over to DSP.
    for event_kind in ('heal-unmuted-dsp', 'heal-muted-dsp', 'mute-stereo', 'select-muted-usb'):
        reset(); m.restored['record'] = directory / ('wp-unlinked-graph-event-' + event_kind + '.restored')
        saved = wp_state_path('wp-unlinked-graph-event-' + event_kind)
        class PostExposeGraphWp(WpAudio):
            def objects(self, kind):
                items = super().objects(kind)
                if kind == 'sources' and event_kind == 'heal-muted-dsp':
                    for item in items:
                        if item['name'] == self.wp_dsp: item['mute'] = True
                return items
        audio = PostExposeGraphWp(default=m.MAPPING, linked=False, generation=1, index=655)
        original_graph = audio.graph; fired = [False]
        def inject_on_post_expose_graph(audio=audio, original_graph=original_graph, fired=fired, event_kind=event_kind):
            if audio.wp_exposed and not fired[0]:
                fired[0] = True
                if event_kind.startswith('heal-'):
                    audio.wp_generation = 2; audio.wp_linked = True; audio.wp_index = 656
                    audio.wp_mapping = dict(obj(m.MAPPING, 65536, False), index=656, properties={
                        m.OWNER: m.WP_OWNER, 'omarchy.asahi-mic.master': DSP, 'omarchy.asahi-mic.generation': '2',
                        'node.group': audio.wp_group, 'object.serial': '656'})
                elif event_kind == 'mute-stereo':
                    audio.wp_mapping['mute'] = True
                else:
                    audio.extra_sources[0]['mute'] = True; audio.default = 'usb-mic'
            return original_graph()
        audio.graph = inject_on_post_expose_graph
        try: m.reconcile(audio, saved)
        except RuntimeError as error:
            if event_kind.startswith('heal-'): assert 'changed during setup' in str(error), error
            else: assert 'did not become ready' in str(error), error
        else: raise AssertionError('unlinked timeout path must raise: ' + event_kind)
        assert fired[0] and not audio.wp_exposed, event_kind
        if event_kind == 'select-muted-usb':
            assert audio.default == 'usb-mic'
        else:
            assert audio.default == m.MAPPING
            if event_kind == 'mute-stereo':
                assert json.loads(saved.read_text())['source']['mute'] is True
            else:
                audio.graph = original_graph
                m.reconcile(audio, saved)
                assert audio.default == m.MAPPING and not audio.wp_exposed, event_kind

    # 6a. Temporarily missing metadata while WirePlumber source exists defers safely without losing saved mute to USB.
    reset(); m.restored['record'] = directory / 'wp-missing-meta.restored'
    saved = wp_state_path('wp-missing-meta')
    saved.write_text(json.dumps({'source': {'volume': [27525, 27525], 'mute': True}}))
    audio = WpAudio(default=m.MAPPING)
    original_graph = audio.graph
    audio.graph = lambda: []
    try: m.reconcile(audio, saved)
    except m.Deferred: pass
    else: raise AssertionError('missing metadata with present WP source must defer')
    assert audio.default == m.MAPPING and m.claim(saved) is None and m.recheck['at'] is not None
    audio.graph = original_graph
    m.reconcile(audio, saved)
    assert audio.default == m.MAPPING and audio.wp_mapping['mute'] is True and not audio.wp_exposed
    # Missing metadata with live mute on unrestored source (saved mute=False) also persists live mute on recovery.
    reset(); m.restored['record'] = directory / 'wp-missing-meta-live-mute.restored'
    saved = wp_state_path('wp-missing-meta-live-mute')
    saved.write_text(json.dumps({'source': {'volume': [27525, 27525], 'mute': False}}))
    audio = WpAudio(default=m.MAPPING); audio.wp_mapping['mute'] = True
    original_graph = audio.graph; audio.graph = lambda: []
    try: m.reconcile(audio, saved)
    except m.Deferred: pass
    audio.graph = original_graph
    m.reconcile(audio, saved)
    assert audio.wp_mapping['mute'] is True and m.gain(audio.wp_mapping) == {'volume': [27525, 27525], 'mute': True}

    # 6b. Muted DSP fallback (and mid-probe DSP mute) must never unmute capture onto stereo mapping.
    reset(); m.restored['record'] = directory / 'wp-muted-dsp.restored'
    saved = wp_state_path('wp-muted-dsp')
    saved.write_text(json.dumps({'source': {'volume': [27525, 27525], 'mute': False}}))
    class MutedDspWp(WpAudio):
        dsp_mute = True
        def objects(self, kind):
            items = super().objects(kind)
            if kind == 'sources':
                for item in items:
                    if item['name'] == self.wp_dsp: item['mute'] = self.dsp_mute
            return items
    audio = MutedDspWp(default=DSP, exposed=True)
    m.reconcile(audio, saved)
    assert audio.default == DSP and audio.wp_exposed and not audio.probes
    # Mid-probe mute of active DSP also prevents switching to unmuted stereo mapping.
    audio.dsp_mute = False
    original_signal = audio.signal
    audio.signal = lambda src: (setattr(audio, 'dsp_mute', True), original_signal(src))[1]
    m.reconcile(audio, saved)
    assert audio.default == DSP and audio.wp_exposed
    # Automatic #505/#99 fallback must refuse an already-muted DSP in both WP and legacy modes.
    for mode in ('505', '99'):
        reset(); m.restored['record'] = directory / ('wp-muted-dest-' + mode + '.restored')
        saved = wp_state_path('wp-muted-dest-' + mode)
        audio = MutedDspWp(default=m.MAPPING, exposed=False); audio.dsp_mute = True
        if mode == '505': audio.carries_signal = False
        else: audio.feeds = {'audio_effect.j416-convolver.monitor'}
        try: m.reconcile(audio, saved)
        except RuntimeError as error: assert 'DSP fallback is muted' in str(error), error
        else: raise AssertionError('muted WP DSP destination must fail with diagnostic: ' + mode)
        assert audio.default == m.MAPPING and not audio.wp_exposed and audio.expose_calls == [True, False] and m.recheck['at'] is not None, mode
        reset(); saved = wp_state_path('legacy-muted-dest-' + mode)
        class MutedDspLegacy(Audio):
            def objects(self, kind):
                items = super().objects(kind)
                if kind == 'sources':
                    for item in items:
                        if item['name'] == DSP: item['mute'] = True
                return items
        audio = MutedDspLegacy(True, m.MAPPING); audio.linked = {90: (21, 'existing'), 91: (22, 'existing')}
        audio.mapping = obj(m.MAPPING, 65536, False)
        if mode == '505': audio.carries_signal = False
        else: audio.feeds = {'audio_effect.j416-convolver.monitor'}
        try: m.reconcile(audio, saved)
        except RuntimeError as error: assert 'DSP fallback is muted' in str(error), error
        else: raise AssertionError('muted legacy DSP destination must fail with diagnostic: ' + mode)
        assert audio.default == m.MAPPING and m.recheck['at'] is not None, mode
    # Unknown DSP mute property reports unknown mute state rather than claiming DSP is muted.
    reset(); m.restored['record'] = directory / 'wp-unknown-dsp-mute.restored'
    saved = wp_state_path('wp-unknown-dsp-mute')
    audio = MutedDspWp(default=m.MAPPING, exposed=False); audio.dsp_mute = None; audio.carries_signal = False
    try: m.reconcile(audio, saved)
    except RuntimeError as error: assert 'mute state is unknown' in str(error), error
    else: raise AssertionError('unknown DSP mute state must report unknown diagnostic')
    assert audio.default == m.MAPPING and not audio.wp_exposed and audio.expose_calls == [True, False]
    # Transitional legacy/virtual retirement must respect muted DSP, concurrent USB choice, and saved mute.
    for retire_kind in ('legacy', 'virtual'):
        for scenario in ('muted-dsp', 'usb-during-unload', 'muted-mapping-load-fail'):
            reset(); saved = wp_state_path('retire-' + retire_kind + '-' + scenario)
            class RetireAudio(Audio):
                def objects(self, kind):
                    items = super().objects(kind)
                    if kind == 'sources':
                        for item in items:
                            if item['name'] == DSP and scenario == 'muted-dsp': item['mute'] = True
                            if item['name'] == 'usb-mic' and scenario == 'usb-during-unload': item['mute'] = True
                    return items
            if retire_kind == 'legacy':
                audio = RetireAudio(existing=False, default=m.LEGACY)
                is_muted = (scenario == 'muted-mapping-load-fail')
                audio.legacy = (obj(m.MAPPING, 32768, False), obj(m.LEGACY, 65536, is_muted))
            else:
                audio = RetireAudio(existing=True, default=m.MAPPING)
                audio.module = dict(VIRTUAL_MODULE); audio.initial_input = 'headphones.monitor'
                audio.linked = {90: (21, 'virtual'), 91: (22, 'virtual')}
                audio.mapping = obj(m.MAPPING, 32768, scenario == 'muted-mapping-load-fail')
            if scenario == 'usb-during-unload':
                original_run = audio.run
                def select_usb_on_unload(*args, audio=audio, original_run=original_run):
                    result = original_run(*args)
                    if args[:2] == ('pactl', 'unload-module'): audio.default = 'usb-mic'
                    return result
                audio.run = select_usb_on_unload
            elif scenario == 'muted-mapping-load-fail':
                audio.fail_module = True
            if scenario == 'muted-mapping-load-fail':
                try: m.reconcile(audio, saved)
                except RuntimeError as error: assert 'module failed' in str(error), error
                else: raise AssertionError('replacement module failure must raise')
                assert audio.default == 'headphones.monitor' and m.migrate_path(saved).exists(), (retire_kind, scenario)
                audio.fail_module = False
                m.reconcile(audio, saved)
                assert audio.default == m.MAPPING and audio.mapping['mute'] is True and not m.migrate_path(saved).exists(), (retire_kind, scenario)
            elif scenario == 'usb-during-unload':
                m.reconcile(audio, saved)
                assert audio.default == 'usb-mic' and ('pactl', 'set-default-source', DSP) not in audio.calls, (retire_kind, scenario)
            else:
                m.reconcile(audio, saved)
                assert audio.default == m.MAPPING and audio.probes == [m.MAPPING] and not m.migrate_path(saved).exists(), (retire_kind, scenario)
    # Transient post-unload Pulse failures (get-default-source or source listing) must preserve .migrate
    # across both legacy and virtual retirement so the next healthy pass selects stereo.
    for retire_kind in ('legacy', 'virtual'):
        for fail_kind in ('default', 'sources'):
            reset(); saved = wp_state_path('retire-' + retire_kind + '-post-unload-' + fail_kind)
            if retire_kind == 'legacy':
                audio = Audio(existing=False, default=m.LEGACY)
                audio.legacy = (obj(m.MAPPING, 32768, False), obj(m.LEGACY, 65536, False))
            else:
                audio = Audio(existing=True, default=m.MAPPING)
                audio.module = dict(VIRTUAL_MODULE); audio.initial_input = 'headphones.monitor'
                audio.linked = {90: (21, 'virtual'), 91: (22, 'virtual')}
                audio.mapping = obj(m.MAPPING, 32768, False)
            unloaded = [False]; original_run = audio.run; original_objects = audio.objects
            def fail_after_unload_run(*args, unloaded=unloaded, original_run=original_run, fail_kind=fail_kind):
                if unloaded[0] and fail_kind == 'default' and args == ('pactl', 'get-default-source'):
                    raise RuntimeError('transient post-unload default failure')
                result = original_run(*args)
                if args[:2] == ('pactl', 'unload-module'): unloaded[0] = True
                return result
            def fail_after_unload_objects(kind, unloaded=unloaded, original_objects=original_objects, fail_kind=fail_kind):
                if unloaded[0] and fail_kind == 'sources' and kind == 'sources':
                    raise RuntimeError('transient post-unload sources failure')
                return original_objects(kind)
            audio.run = fail_after_unload_run; audio.objects = fail_after_unload_objects
            try: m.reconcile(audio, saved)
            except RuntimeError as error: assert 'transient post-unload' in str(error), error
            else: raise AssertionError('post-unload query failure must propagate')
            assert audio.default == 'headphones.monitor' and m.migrate_path(saved).exists(), (retire_kind, fail_kind)
            audio.run = original_run; audio.objects = original_objects
            m.reconcile(audio, saved)
            assert audio.default == m.MAPPING and audio.probes == [m.MAPPING] and not m.migrate_path(saved).exists(), (retire_kind, fail_kind)

    # 6c. Mid-exposure mute (#505) and mid-route mute (#99) must never switch to unmuted DSP (WP & legacy).
    reset(); m.restored['record'] = directory / 'wp-mid-exp-mute.restored'
    saved = wp_state_path('wp-mid-exp-mute')
    audio = WpAudio(default=m.MAPPING)
    audio.carries_signal = False
    def mute_on_expose(expose):
        audio.expose_calls.append(expose)
        audio.wp_exposed = bool(expose)
        if expose: audio.wp_mapping['mute'] = True
    audio.set_dsp_exposed = mute_on_expose
    m.reconcile(audio, saved)
    assert audio.default == m.MAPPING and not audio.wp_exposed and m.probed['pending'] is True
    reset(); m.restored['record'] = directory / 'wp-mid-route-mute.restored'
    saved = wp_state_path('wp-mid-route-mute')
    checked = set()
    audio = WpAudio(default=m.MAPPING)
    audio.feeds = {'audio_effect.j416-convolver.monitor'}
    original_route = audio.route
    audio.route = lambda: (audio.wp_mapping.update(mute=True), original_route())[1]
    m.reconcile(audio, saved, checked=checked)
    assert audio.default == m.MAPPING and not audio.wp_exposed and m.probed['pending'] is True
    assert ('misroute', 'wp', m.wp_source_instance(audio.wp_mapping)) not in checked
    # Legacy mid-route mute (during route() or final get-default-source) must stay on muted mapping.
    reset()
    audio = Audio(True, m.MAPPING); audio.linked = {90: (21, 'existing'), 91: (22, 'existing')}
    audio.mapping = obj(m.MAPPING, 65536, False); audio.feeds = {'audio_effect.j416-convolver.monitor'}
    original_route = audio.route
    audio.route = lambda: (audio.mapping.update(mute=True), original_route())[1]
    m.reconcile(audio, wp_state_path('legacy-mid-route-mute'))
    assert audio.default == m.MAPPING and m.probed['pending'] is True
    reset()
    audio = Audio(True, m.MAPPING); audio.linked = {90: (21, 'existing'), 91: (22, 'existing')}
    audio.mapping = obj(m.MAPPING, 65536, False); audio.feeds = {'audio_effect.j416-convolver.monitor'}
    original_run = audio.run
    def mute_on_post_route_default(*args):
        res = original_run(*args)
        if args == ('pactl', 'get-default-source') and audio.routes: audio.mapping['mute'] = True
        return res
    audio.run = mute_on_post_route_default
    m.reconcile(audio, wp_state_path('legacy-post-route-default-mute'))
    assert audio.default == m.MAPPING and m.probed['pending'] is True

    # 6d. Generation race during signal(), #505 exposure, or #99 route() aborts before handover/save.
    reset(); m.restored['record'] = directory / 'wp-gen-race.restored'
    saved = wp_state_path('wp-gen-race')
    saved.write_text(json.dumps({'source': {'volume': [27525, 27525], 'mute': False}}))
    audio = WpAudio(default=DSP, exposed=True, generation=1, index=655)
    original_signal = audio.signal
    def bump_gen(a):
        a.wp_generation = 2; a.wp_index = 656
        a.wp_mapping = dict(obj(m.MAPPING, 65536, False), index=656, properties={
            m.OWNER: m.WP_OWNER, 'omarchy.asahi-mic.master': DSP, 'omarchy.asahi-mic.generation': '2',
            'node.group': a.wp_group, 'object.serial': '656'})
    audio.signal = lambda src: (original_signal(src), bump_gen(audio))[0]
    try: m.reconcile(audio, saved)
    except RuntimeError as error: assert 'changed before selecting input' in str(error), error
    else: raise AssertionError('generation race during signal() must abort')
    assert audio.default == DSP and json.loads(saved.read_text()) == {'source': {'volume': [27525, 27525], 'mute': False}}
    # Generation race during #505 exposure aborts BEFORE handover, re-hides DSP, and schedules retry.
    reset(); m.restored['record'] = directory / 'wp-gen-race-505.restored'
    saved = wp_state_path('wp-gen-race-505')
    audio = WpAudio(default=m.MAPPING); audio.carries_signal = False
    original_expose = audio.set_dsp_exposed
    audio.set_dsp_exposed = lambda expose: (original_expose(expose), bump_gen(audio) if expose else None)[0]
    try: m.reconcile(audio, saved)
    except RuntimeError as error: assert 'changed before fallback handover' in str(error), error
    else: raise AssertionError('generation race during #505 exposure must abort before handover')
    assert audio.default == m.MAPPING and not audio.wp_exposed and m.recheck['at'] is not None
    # Generation race during #99 route() and #99 exposure aborts, re-hides DSP, and schedules retry.
    reset(); m.restored['record'] = directory / 'wp-gen-race-99.restored'
    saved = wp_state_path('wp-gen-race-99')
    audio = WpAudio(default=m.MAPPING); audio.feeds = {'audio_effect.j416-convolver.monitor'}
    original_route = audio.route
    audio.route = lambda: (original_route(), bump_gen(audio))[0]
    try: m.reconcile(audio, saved)
    except RuntimeError as error: assert 'changed before fallback handover' in str(error), error
    else: raise AssertionError('generation race during #99 route() must abort before handover')
    assert audio.default == m.MAPPING and not audio.expose_calls and m.recheck['at'] is not None
    reset(); m.restored['record'] = directory / 'wp-gen-race-99-exp.restored'
    saved = wp_state_path('wp-gen-race-99-exp')
    audio = WpAudio(default=m.MAPPING); audio.feeds = {'audio_effect.j416-convolver.monitor'}
    original_expose = audio.set_dsp_exposed
    audio.set_dsp_exposed = lambda expose: (original_expose(expose), bump_gen(audio) if expose else None)[0]
    try: m.reconcile(audio, saved)
    except RuntimeError as error: assert 'changed before fallback handover' in str(error), error
    else: raise AssertionError('generation race during #99 exposure must abort before handover')
    assert audio.default == m.MAPPING and not audio.wp_exposed and m.recheck['at'] is not None

    # 6e. Delayed DSP exposure during #505 and #99 must report waiting and schedule retry (and ignored set-default-source too).
    reset(); m.restored['record'] = directory / 'wp-505-delay.restored'
    saved = wp_state_path('wp-505-delay')
    class DelayedExposeWp(WpAudio):
        allow_visible = False
        ignore_dsp_select = False
        def set_dsp_exposed(self, expose):
            self.expose_calls.append(expose)
            self.wp_exposed = bool(expose) and self.allow_visible
        def run(self, *args):
            if self.ignore_dsp_select and args[:2] == ('pactl', 'set-default-source') and args[2] == self.wp_dsp:
                self.calls.append(args); return ''
            return super().run(*args)
    for ignore_sel in (False, True):
        reset(); m.restored['record'] = directory / ('wp-505-delay-' + str(ignore_sel) + '.restored')
        audio = DelayedExposeWp(default=m.MAPPING); audio.carries_signal = False
        audio.allow_visible = ignore_sel; audio.ignore_dsp_select = ignore_sel
        try: m.reconcile(audio, wp_state_path('wp-505-delay-' + str(ignore_sel)))
        except RuntimeError as error:
            assert 'no signal' in str(error) and 'waiting for the DSP fallback' in str(error), error
        else: raise AssertionError('#505 without confirmed handover must report waiting')
        assert audio.default == m.MAPPING and m.recheck['at'] is not None
    # Concurrent USB selection during linked #505 exposure keeps USB AND re-hides DSP.
    reset(); m.restored['record'] = directory / 'wp-505-usb-race.restored'
    audio = WpAudio(default=m.MAPPING); audio.carries_signal = False
    def usb_on_expose(expose):
        audio.expose_calls.append(expose)
        audio.wp_exposed = bool(expose)
        if expose: audio.default = 'usb-mic'
    audio.set_dsp_exposed = usb_on_expose
    try: m.reconcile(audio, wp_state_path('wp-505-usb-race'))
    except RuntimeError as error: assert 'no signal' in str(error), error
    else: raise AssertionError('silent mapping must still be reported')
    assert audio.default == 'usb-mic' and not audio.wp_exposed
    # Legacy #505 ignored set-default-source also schedules retry and reports waiting.
    reset()
    class IgnoredDspLegacy(Audio):
        def run(self, *args):
            if args[:2] == ('pactl', 'set-default-source') and args[2] == DSP:
                self.calls.append(args); return ''
            return super().run(*args)
    audio = IgnoredDspLegacy(True, m.MAPPING); audio.linked = {90: (21, 'existing'), 91: (22, 'existing')}
    audio.mapping = obj(m.MAPPING, 65536, False); audio.carries_signal = False
    try: m.reconcile(audio, wp_state_path('legacy-505-ignored'))
    except RuntimeError as error: assert 'no signal' in str(error) and 'waiting for the DSP fallback' in str(error), error
    else: raise AssertionError('legacy #505 ignored handover must report waiting')
    assert audio.default == m.MAPPING and m.recheck['at'] is not None
    # Legacy #99 ignored set-default-source also schedules retry and reports waiting.
    reset(); checked = set()
    audio = IgnoredDspLegacy(True, m.MAPPING); audio.linked = {90: (21, 'existing'), 91: (22, 'existing')}
    audio.mapping = obj(m.MAPPING, 65536, False); audio.feeds = {'audio_effect.j416-convolver.monitor'}
    try: m.reconcile(audio, wp_state_path('legacy-99-ignored'), checked=checked)
    except RuntimeError as error:
        assert 'waiting for the DSP fallback' in str(error) and 'default input is the DSP' not in str(error), error
    else: raise AssertionError('legacy #99 ignored handover must report waiting')
    assert audio.default == m.MAPPING and m.recheck['at'] is not None and not any(x[0] == 'misroute' for x in checked if isinstance(x, tuple))
    reset(); m.restored['record'] = directory / 'wp-99-delay.restored'
    saved = wp_state_path('wp-99-delay')
    checked = set()
    audio = DelayedExposeWp(default=m.MAPPING)
    audio.feeds = {'audio_effect.j416-convolver.monitor'}
    try: m.reconcile(audio, saved, checked=checked)
    except RuntimeError as error:
        assert 'waiting for the DSP fallback' in str(error), error
        assert 'default input is the DSP' not in str(error), error
    else: raise AssertionError('misroute with delayed exposure must report error')
    assert audio.default == m.MAPPING and not any(x[0] in ('route', 'misroute') for x in checked if isinstance(x, tuple))
    assert False not in audio.expose_calls and m.recheck['at'] is not None
    audio.allow_visible = True
    try: m.reconcile(audio, saved, checked=checked)
    except RuntimeError as error: assert 'default input is the DSP' in str(error), error
    else: raise AssertionError('misroute handover must still report error')
    assert audio.default == DSP and audio.wp_exposed

    # 6f. Legacy #316 trap: explicitly configured DSP (initially or concurrently during signal()) is not displaced by muted remap.
    reset()
    saved = wp_state_path('legacy-explicit-dsp')
    saved.write_text(json.dumps({'source': {'volume': [27525, 27525], 'mute': True}}))
    class ExplicitDspAudio(Audio):
        def graph(self):
            return super().graph() + [dict(id=41, type='PipeWire:Interface:Metadata', props={'metadata.name': 'default'},
                                           metadata=[dict(subject=0, key='default.configured.audio.source',
                                                          type='Spa:String:JSON', value={'name': DSP})])]
    audio = ExplicitDspAudio(existing=False, default=DSP)
    m.reconcile(audio, saved)
    assert audio.default == DSP and audio.mapping['mute'] is True, 'newly created muted remap must not displace explicitly selected DSP'
    reset()
    saved = wp_state_path('legacy-explicit-dsp-race')
    audio = Audio(existing=False, default=DSP)
    original_graph = audio.graph
    audio.graph = lambda: original_graph() + ([dict(id=41, type='PipeWire:Interface:Metadata', props={'metadata.name': 'default'},
                                            metadata=[dict(subject=0, key='default.configured.audio.source',
                                                           type='Spa:String:JSON', value={'name': DSP})])] if audio.probes else [])
    audio.signal = lambda src: (audio.probes.append(src), audio.mapping.update(mute=True), False)[2]
    m.reconcile(audio, saved)
    assert audio.default == DSP and audio.mapping['mute'] is True, 'concurrent explicit DSP + mute during probe must not displace DSP'

    # 7. Upgrading from 0.2.x module-remap-source (and 0.1.2/legacy) under WirePlumber mode.
    reset(); m.restored['record'] = directory / 'wp-retire.restored'
    saved = wp_state_path('wp-retire')
    audio = WpAudio(default=m.MAPPING)
    audio.remap_module = dict(index='40', name=EXISTING[0], argument=EXISTING[1])
    audio.remap_source = dict(obj(m.MAPPING, 39321, False), index=901)
    audio.extra_links = [dict(id=777, type='PipeWire:Interface:Link', info={'props': {m.OWNER: 'old-uuid'}})]
    m.reconcile(audio, saved)
    assert audio.remap_module is None and not audio.extra_links
    assert audio.default == m.MAPPING and m.gain(audio.wp_mapping) == {'volume': [39321, 39321], 'mute': False}
    # Retiring a muted remap restores mute BEFORE selecting WP's replacement,
    # recovers after a failed volume restore, and cancels if user selects USB.
    reset(); m.restored['record'] = directory / 'wp-retire-mute-order.restored'
    saved = wp_state_path('wp-retire-mute-order')
    class FailVolWp(WpAudio):
        fail_vol = True
        def run(self, *args):
            if self.fail_vol and args[:2] == ('pactl', 'set-source-volume'):
                self.calls.append(args); raise RuntimeError('pactl set-source-volume failed')
            return super().run(*args)
    audio = FailVolWp(default=m.MAPPING)
    audio.remap_module = dict(index='40', name=EXISTING[0], argument=EXISTING[1])
    audio.remap_source = dict(obj(m.MAPPING, 27525, True), index=901)
    audio.default = m.MAPPING
    original_run = audio.run
    def unload_drops_default(*args):
        res = original_run(*args)
        if args[:2] == ('pactl', 'unload-module'): audio.default = 'headphones.monitor'
        return res
    audio.run = unload_drops_default
    try: m.reconcile(audio, saved)
    except RuntimeError as error: assert 'set-source-volume' in str(error), error
    else: raise AssertionError('volume restore failure must abort migration selection')
    assert audio.wp_mapping['mute'] is True and audio.default == 'headphones.monitor'
    assert m.migrate_path(saved).exists(), 'failed migration must keep pending selection marker'
    audio.fail_vol = False
    m.reconcile(audio, saved)
    assert audio.default == m.MAPPING and audio.wp_mapping['mute'] is True
    assert m.gain(audio.wp_mapping) == {'volume': [27525, 27525], 'mute': True} and not m.migrate_path(saved).exists()
    # Delayed WP appearance after retiring old remap still recovers off headphones.monitor.
    reset(); m.restored['record'] = directory / 'wp-retire-delayed.restored'
    saved = wp_state_path('wp-retire-delayed')
    audio = WpAudio(default=m.MAPPING); audio.wp_present = False; audio.wp_linked = False
    audio.remap_module = dict(index='40', name=EXISTING[0], argument=EXISTING[1])
    audio.remap_source = dict(obj(m.MAPPING, 32768, True), index=901)
    original_run = audio.run
    def unload_drops_delayed(*args):
        res = original_run(*args)
        if args[:2] == ('pactl', 'unload-module'): audio.default = 'headphones.monitor'
        return res
    audio.run = unload_drops_delayed
    try: m.reconcile(audio, saved)
    except RuntimeError as error: assert 'did not become ready' in str(error), error
    else: raise AssertionError('missing WP replacement must fail readiness')
    assert audio.default == 'headphones.monitor' and m.migrate_path(saved).exists()
    audio.wp_present = True; audio.wp_linked = True
    m.reconcile(audio, saved)
    assert audio.default == m.MAPPING and audio.wp_mapping['mute'] is True and not m.migrate_path(saved).exists()
    # Muting WP replacement right after unloading an unmuted remap must NEVER send set-source-mute 0.
    reset(); m.restored['record'] = directory / 'wp-retire-live-mute.restored'
    saved = wp_state_path('wp-retire-live-mute')
    audio = WpAudio(default=m.MAPPING)
    audio.remap_module = dict(index='40', name=EXISTING[0], argument=EXISTING[1])
    audio.remap_source = dict(obj(m.MAPPING, 39321, False), index=901)
    original_run = audio.run
    def mute_wp_on_unload(*args):
        res = original_run(*args)
        if args[:2] == ('pactl', 'unload-module'):
            audio.default = 'headphones.monitor'; audio.wp_mapping['mute'] = True
        return res
    audio.run = mute_wp_on_unload
    m.reconcile(audio, saved)
    assert ('pactl', 'set-source-mute', m.MAPPING, '0') not in audio.calls, 'must never unmute a live-muted WP replacement'
    assert audio.default == m.MAPPING and m.gain(audio.wp_mapping) == {'volume': [39321, 39321], 'mute': True}
    # Selecting USB right after unloading a muted remap cancels pending migration and keeps USB.
    reset(); m.restored['record'] = directory / 'wp-retire-usb.restored'
    saved = wp_state_path('wp-retire-usb')
    audio = WpAudio(default=m.MAPPING)
    audio.remap_module = dict(index='40', name=EXISTING[0], argument=EXISTING[1])
    audio.remap_source = dict(obj(m.MAPPING, 27525, True), index=901)
    original_run = audio.run
    def usb_on_unload(*args):
        res = original_run(*args)
        if args[:2] == ('pactl', 'unload-module'): audio.default = 'usb-mic'
        return res
    audio.run = usb_on_unload
    m.reconcile(audio, saved)
    assert audio.default == 'usb-mic' and not m.migrate_path(saved).exists()
    # Generation change between gain restore and migration selection aborts before selecting unrestored gen 2.
    reset(); m.restored['record'] = directory / 'wp-retire-gen.restored'
    saved = wp_state_path('wp-retire-gen')
    audio = WpAudio(default=m.MAPPING, generation=1, index=655)
    audio.remap_module = dict(index='40', name=EXISTING[0], argument=EXISTING[1])
    audio.remap_source = dict(obj(m.MAPPING, 27525, True), index=901)
    original_run = audio.run
    def swap_gen_after_vol(*args):
        res = original_run(*args)
        if args[:2] == ('pactl', 'unload-module'):
            audio.default = 'headphones.monitor'
        elif args[:2] == ('pactl', 'set-source-volume') and audio.wp_generation == 1:
            audio.wp_generation = 2; audio.wp_index = 656
            audio.wp_mapping = dict(obj(m.MAPPING, 65536, False), index=656, properties={
                m.OWNER: m.WP_OWNER, 'omarchy.asahi-mic.master': DSP, 'omarchy.asahi-mic.generation': '2',
                'node.group': audio.wp_group, 'object.serial': '656'})
        return res
    audio.run = swap_gen_after_vol
    try: m.reconcile(audio, saved)
    except RuntimeError as error: assert 'changed during gain restoration' in str(error), error
    else: raise AssertionError('generation swap during migration restore must abort before selection')
    assert audio.default == 'headphones.monitor' and m.migrate_path(saved).exists()
    m.reconcile(audio, saved)
    assert audio.default == m.MAPPING and audio.wp_mapping['mute'] is True and not m.migrate_path(saved).exists()
    # Generation swap during the final get-default-source before muted migration selection,
    # or before #505/#99 DSP handover, must abort before set-default-source runs.
    reset(); m.restored['record'] = directory / 'wp-retire-gen-final-default.restored'
    saved = wp_state_path('wp-retire-gen-final-default')
    saved.write_text(json.dumps({'source': {'volume': [27525, 27525], 'mute': True}}))
    m.set_migrating(saved)
    audio = WpAudio(default='headphones.monitor', generation=1, index=655)
    restored_seen = [False]; default_after_restore = [0]; original_run = audio.run
    def swap_on_final_migrate_default(*args):
        res = original_run(*args)
        if args[:2] == ('pactl', 'set-source-volume'): restored_seen[0] = True
        elif args == ('pactl', 'get-default-source') and restored_seen[0]:
            default_after_restore[0] += 1
            if default_after_restore[0] == 2: bump_gen(audio)
        return res
    audio.run = swap_on_final_migrate_default
    try: m.reconcile(audio, saved)
    except RuntimeError as error: assert 'changed before selecting input' in str(error), error
    else: raise AssertionError('generation swap during final default query must abort before selection')
    assert audio.default == 'headphones.monitor' and m.migrate_path(saved).exists()
    audio.run = original_run
    m.reconcile(audio, saved)
    assert audio.default == m.MAPPING and audio.wp_mapping['mute'] is True and not m.migrate_path(saved).exists()
    for mode in ('505', '99'):
        reset(); m.restored['record'] = directory / ('wp-gen-final-handover-' + mode + '.restored')
        saved = wp_state_path('wp-gen-final-handover-' + mode)
        audio = WpAudio(default=m.MAPPING, generation=1, index=655)
        if mode == '505': audio.carries_signal = False
        else: audio.feeds = {'audio_effect.j416-convolver.monitor'}
        original_run = audio.run; swapped = [False]
        def swap_on_final_dsp_default(*args, audio=audio, original_run=original_run, swapped=swapped):
            res = original_run(*args)
            if args == ('pactl', 'get-default-source') and audio.wp_exposed and not swapped[0]:
                swapped[0] = True; bump_gen(audio)
            return res
        audio.run = swap_on_final_dsp_default
        try: m.reconcile(audio, saved)
        except RuntimeError as error: assert 'changed before fallback handover' in str(error), error
        else: raise AssertionError('generation swap during final handover default query must abort: ' + mode)
        assert audio.default == m.MAPPING and not audio.wp_exposed and m.recheck['at'] is not None, mode
    # Hotplugging a muted USB mic between source listing and get-default-source cancels .migrate.
    reset(); m.restored['record'] = directory / 'wp-retire-hotplug-usb.restored'
    saved = wp_state_path('wp-retire-hotplug-usb')
    audio = WpAudio(default=m.MAPPING)
    audio.remap_module = dict(index='40', name=EXISTING[0], argument=EXISTING[1])
    audio.remap_source = dict(obj(m.MAPPING, 39321, False), index=901)
    hotplugged = [False]
    original_run = audio.run
    def hotplug_on_get_default(*args):
        if args == ('pactl', 'get-default-source') and audio.remap_module is None and not hotplugged[0]:
            hotplugged[0] = True
            audio.extra_sources.append(dict(name='usb-hotplug', ports=[], active_port=None, monitor_source='',
                                            properties={'priority.session': '5', 'device.class': 'sound'}, volume={}, mute=True))
            audio.default = 'usb-hotplug'
        return original_run(*args)
    audio.run = hotplug_on_get_default
    m.reconcile(audio, saved)
    assert audio.default == 'usb-hotplug' and not m.migrate_path(saved).exists(), 'hotplugged muted USB must cancel .migrate'
    # Silent (#505) replacement during migration off a monitor exposes DSP and hands over to DSP.
    reset(); m.restored['record'] = directory / 'wp-retire-silent.restored'
    saved = wp_state_path('wp-retire-silent')
    audio = WpAudio(default=m.MAPPING); audio.carries_signal = False
    audio.remap_module = dict(index='40', name=EXISTING[0], argument=EXISTING[1])
    audio.remap_source = dict(obj(m.MAPPING, 39321, False), index=901)
    original_run = audio.run
    def drop_to_mon_silent(*args):
        res = original_run(*args)
        if args[:2] == ('pactl', 'unload-module'): audio.default = 'headphones.monitor'
        return res
    audio.run = drop_to_mon_silent
    try: m.reconcile(audio, saved)
    except RuntimeError as error: assert 'no signal' in str(error), error
    else: raise AssertionError('silent migration replacement must report no signal')
    assert audio.default == DSP and audio.wp_exposed and not m.migrate_path(saved).exists()
    # Same-name unlinked replacement losing DSP mid-poll (or monitor swap during readiness) keeps .migrate.
    reset(); m.restored['record'] = directory / 'wp-retire-unlinked-loss.restored'
    saved = wp_state_path('wp-retire-unlinked-loss')
    audio = WpAudio(default=m.MAPPING, linked=False)
    audio.remap_module = dict(index='40', name=EXISTING[0], argument=EXISTING[1])
    audio.remap_source = dict(obj(m.MAPPING, 39321, False), index=901)
    audio.pause = lambda: setattr(audio, 'no_dsp', True)
    try: m.reconcile(audio, saved)
    except RuntimeError as error: assert 'changed during setup' in str(error), error
    else: raise AssertionError('DSP loss during unlinked migration poll must fail')
    assert m.migrate_path(saved).exists(), '.migrate must survive unlinked replacement loss'
    audio.no_dsp = False; audio.wp_linked = True; audio.default = 'headphones.monitor'
    audio.wp_generation = 2; audio.wp_index = 658
    audio.wp_mapping = dict(obj(m.MAPPING, 65536, False), index=658, properties={
        m.OWNER: m.WP_OWNER, 'omarchy.asahi-mic.master': DSP, 'omarchy.asahi-mic.generation': '2',
        'node.group': audio.wp_group, 'object.serial': '658'})
    m.reconcile(audio, saved)
    assert audio.default == m.MAPPING and not m.migrate_path(saved).exists()
    # Monitor-to-monitor switch during readiness still completes migration cleanly.
    reset(); m.restored['record'] = directory / 'wp-retire-mon-swap.restored'
    saved = wp_state_path('wp-retire-mon-swap')
    m.set_migrating(saved)
    audio = WpAudio(default='headphones.monitor', linked=False)
    def swap_mon_and_link():
        audio.default = 'speakers.monitor'; audio.wp_linked = True
    audio.pause = swap_mon_and_link
    m.reconcile(audio, saved)
    assert audio.default == m.MAPPING and not m.migrate_path(saved).exists()
    # Ignored set-default-source MAPPING during migration keeps .migrate AND schedules prompt retry.
    reset(); m.restored['record'] = directory / 'wp-retire-ignored.restored'
    saved = wp_state_path('wp-retire-ignored')
    m.set_migrating(saved)
    class IgnoredMigrateWp(WpAudio):
        def run(self, *args):
            if args[:2] == ('pactl', 'set-default-source') and args[2] == m.MAPPING:
                self.calls.append(args); return ''
            return super().run(*args)
    audio = IgnoredMigrateWp(default='headphones.monitor')
    m.reconcile(audio, saved)
    assert audio.default == 'headphones.monitor' and m.migrate_path(saved).exists() and m.recheck['at'] is not None
    # Exposure timeout during silent migration while USB becomes default or stereo is muted clears exposure immediately.
    reset(); m.restored['record'] = directory / 'wp-retire-exp-timeout-usb.restored'
    saved = wp_state_path('wp-retire-exp-timeout-usb')
    m.set_migrating(saved)
    class ExpTimeoutWp(WpAudio):
        pulse_dsp_visible = False
        on_expose_cb = None
        def set_dsp_exposed(self, expose):
            self.expose_calls.append(expose)
            self.wp_exposed = bool(expose)
            if expose and self.on_expose_cb: self.on_expose_cb(self)
        def objects(self, kind):
            items = super().objects(kind)
            if kind == 'sources' and not self.pulse_dsp_visible:
                items = [item for item in items if item.get('name') != self.wp_dsp]
            return items
    audio = ExpTimeoutWp(default='headphones.monitor'); audio.carries_signal = False
    audio.on_expose_cb = lambda a: setattr(a, 'default', 'usb-mic')
    try: m.reconcile(audio, saved)
    except RuntimeError as error: assert 'no signal' in str(error), error
    else: raise AssertionError('silent mapping must still report error')
    assert audio.default == 'usb-mic' and not m.migrate_path(saved).exists() and not audio.wp_exposed and audio.expose_calls[-1] is False
    # Concurrent stereo mute during exposure timeout revokes DSP visibility in linked #505,
    # linked #99, and unlinked paths even when WirePlumber metadata ack is also delayed.
    for ack_meta in (True, False):
        reset(); m.restored['record'] = directory / ('wp-linked-exp-timeout-mute-' + str(ack_meta) + '.restored')
        saved = wp_state_path('wp-linked-exp-timeout-mute-' + str(ack_meta))
        class DelayedAckExpWp(ExpTimeoutWp):
            def set_dsp_exposed(self, expose):
                self.expose_calls.append(expose)
                if ack_meta: self.wp_exposed = bool(expose)
                if expose and self.on_expose_cb: self.on_expose_cb(self)
        audio = DelayedAckExpWp(default=m.MAPPING); audio.carries_signal = False
        audio.on_expose_cb = lambda a: a.wp_mapping.update(mute=True)
        m.reconcile(audio, saved)
        assert audio.default == m.MAPPING and not audio.wp_exposed and audio.expose_calls == [True, False] and m.probed['pending'] is True
        reset(); m.restored['record'] = directory / ('wp-route-exp-timeout-mute-' + str(ack_meta) + '.restored')
        saved = wp_state_path('wp-route-exp-timeout-mute-' + str(ack_meta))
        audio = DelayedAckExpWp(default=m.MAPPING); audio.feeds = {'audio_effect.j416-convolver.monitor'}
        audio.on_expose_cb = lambda a: a.wp_mapping.update(mute=True)
        m.reconcile(audio, saved)
        assert audio.default == m.MAPPING and not audio.wp_exposed and audio.expose_calls == [True, False] and m.probed['pending'] is True
    reset(); m.restored['record'] = directory / 'wp-unlinked-exp-timeout-mute.restored'
    saved = wp_state_path('wp-unlinked-exp-timeout-mute')
    audio = ExpTimeoutWp(default=m.MAPPING, linked=False)
    audio.on_expose_cb = lambda a: a.wp_mapping.update(mute=True)
    try: m.reconcile(audio, saved)
    except RuntimeError as error: assert 'did not become ready' in str(error), error
    else: raise AssertionError('unlinked WP replacement must fail')
    assert audio.default == m.MAPPING and not audio.wp_exposed and audio.expose_calls == [True, False]
    # Concurrent mute during #505/#99 exposure followed by generation swap before save_state
    # must persist mute so the replacement generation stays muted and never runs set-source-mute 0.
    for mode in ('505', '99'):
        reset(); m.restored['record'] = directory / ('wp-mute-gen-swap-' + mode + '.restored')
        saved = wp_state_path('wp-mute-gen-swap-' + mode)
        saved.write_text(json.dumps({'source': {'volume': [27525, 27525], 'mute': False}}))
        audio = ExpTimeoutWp(default=m.MAPPING, generation=1, index=655)
        if mode == '505': audio.carries_signal = False
        else: audio.feeds = {'audio_effect.j416-convolver.monitor'}
        swapped = [False]
        original_graph = audio.graph
        def mute_then_swap_on_final_check(a=audio):
            a.wp_mapping['mute'] = True
            a.graph = lambda: (bump_gen(a) if (not swapped[0] and swapped.__setitem__(0, True) is None) else None, original_graph())[1]
        audio.on_expose_cb = mute_then_swap_on_final_check
        try: m.reconcile(audio, saved)
        except RuntimeError as error: assert 'changed before saving state' in str(error), error
        else: raise AssertionError('generation swap before save_state must abort: ' + mode)
        assert audio.expose_calls == [True, False] and json.loads(saved.read_text())['source']['mute'] is True, mode
        audio.graph = original_graph; audio.carries_signal = True; audio.feeds = {m.MAPPING}; audio.calls.clear()
        m.reconcile(audio, saved)
        assert audio.wp_mapping['mute'] is True and ('pactl', 'set-source-mute', m.MAPPING, '0') not in audio.calls, mode
    # Transient Pulse source query exception after requesting DSP exposure revokes exposure
    # and schedules retry across #505, #99, and unlinked paths, while preserving active DSP default.
    for mode in ('505', '99', 'unlinked'):
        reset(); m.restored['record'] = directory / ('wp-exp-query-err-' + mode + '.restored')
        saved = wp_state_path('wp-exp-query-err-' + mode)
        audio = WpAudio(default=m.MAPPING, linked=(mode != 'unlinked'))
        if mode == '505': audio.carries_signal = False
        elif mode == '99': audio.feeds = {'audio_effect.j416-convolver.monitor'}
        original_objects = audio.objects
        armed = [False]
        def arm_fail(expose, audio=audio, armed=armed):
            audio.expose_calls.append(expose)
            audio.wp_exposed = bool(expose)
            if expose: armed[0] = True
        def fail_once_objects(kind, original_objects=original_objects, armed=armed):
            if kind == 'sources' and armed[0]:
                armed[0] = False; raise RuntimeError('transient Pulse query failure')
            return original_objects(kind)
        audio.set_dsp_exposed = arm_fail
        audio.objects = fail_once_objects
        try: m.reconcile(audio, saved)
        except RuntimeError as error: assert 'transient Pulse query failure' in str(error), error
        else: raise AssertionError('transient query error must propagate: ' + mode)
        assert audio.expose_calls == [True, False] and not audio.wp_exposed and m.recheck['at'] is not None, mode
    # Inverse: if DSP handover already succeeded before a transient save_state error, keep DSP exposed.
    reset(); m.restored['record'] = directory / 'wp-exp-active-save-err.restored'
    saved = wp_state_path('wp-exp-active-save-err')
    audio = WpAudio(default=m.MAPPING); audio.carries_signal = False
    original_objects = audio.objects
    fail_after_dsp = [True]
    def fail_save_on_dsp(kind):
        if kind == 'sources' and audio.default == DSP and fail_after_dsp[0]:
            fail_after_dsp[0] = False; raise RuntimeError('transient save query failure')
        return original_objects(kind)
    audio.objects = fail_save_on_dsp
    try: m.reconcile(audio, saved)
    except RuntimeError as error: assert 'transient save query failure' in str(error), error
    else: raise AssertionError('transient save failure must propagate')
    assert audio.default == DSP and audio.wp_exposed and audio.expose_calls == [True]
    # Exposure polling sees muted gen 1 on poll 1 before gen 2 + DSP appear on poll 2:
    # mute must still persist across #505, #99, and unlinked paths.
    for mode in ('505', '99', 'unlinked'):
        reset(); m.restored['record'] = directory / ('wp-poll-mute-gen-' + mode + '.restored')
        saved = wp_state_path('wp-poll-mute-gen-' + mode)
        saved.write_text(json.dumps({'source': {'volume': [27525, 27525], 'mute': False}}))
        audio = ExpTimeoutWp(default=m.MAPPING, linked=(mode != 'unlinked'), generation=1, index=655)
        if mode == '505': audio.carries_signal = False
        elif mode == '99': audio.feeds = {'audio_effect.j416-convolver.monitor'}
        def start_poll_muted(a=audio):
            a.wp_mapping['mute'] = True
            def swap_on_pause():
                bump_gen(a); a.wp_linked = True; a.pulse_dsp_visible = True
            a.pause = swap_on_pause
        audio.on_expose_cb = start_poll_muted
        try: m.reconcile(audio, saved)
        except RuntimeError as error: assert 'changed' in str(error), error
        else: raise AssertionError('gen swap during exposure poll must abort: ' + mode)
        assert json.loads(saved.read_text())['source']['mute'] is True and audio.expose_calls == [True, False], mode
        audio.carries_signal = True; audio.feeds = {m.MAPPING}; audio.calls.clear(); audio.pause = lambda: None
        m.reconcile(audio, saved)
        assert audio.wp_mapping['mute'] is True and ('pactl', 'set-source-mute', m.MAPPING, '0') not in audio.calls, mode
    # Failed exposure revocation during concurrent mute schedules prompt retry across all 3 paths.
    for mode in ('505', '99', 'unlinked'):
        reset(); m.restored['record'] = directory / ('wp-revoke-err-' + mode + '.restored')
        saved = wp_state_path('wp-revoke-err-' + mode)
        audio = WpAudio(default=m.MAPPING, linked=(mode != 'unlinked'))
        if mode == '505': audio.carries_signal = False
        elif mode == '99': audio.feeds = {'audio_effect.j416-convolver.monitor'}
        def fail_revoke(expose, audio=audio):
            audio.expose_calls.append(expose)
            if expose: audio.wp_exposed = True; audio.wp_mapping['mute'] = True
            else: raise RuntimeError('metadata revoke failed')
        audio.set_dsp_exposed = fail_revoke
        try: m.reconcile(audio, saved)
        except RuntimeError as error: assert 'metadata revoke failed' in str(error), error
        else: raise AssertionError('failed revocation must propagate: ' + mode)
        assert audio.expose_calls == [True, False] and m.recheck['at'] is not None, mode
    # Confirmed DSP handover stays exposed and schedules retry even if Pulse becomes totally unavailable.
    for mode in ('505', '99', 'unlinked'):
        reset(); m.restored['record'] = directory / ('wp-confirmed-pulse-down-' + mode + '.restored')
        saved = wp_state_path('wp-confirmed-pulse-down-' + mode)
        audio = WpAudio(default=m.MAPPING, linked=(mode != 'unlinked'))
        if mode == '505': audio.carries_signal = False
        elif mode == '99': audio.feeds = {'audio_effect.j416-convolver.monitor'}
        confirmed = [False]; original_run = audio.run; original_objects = audio.objects
        def run_down(*args, confirmed=confirmed, original_run=original_run):
            if confirmed[0]: raise RuntimeError('Pulse temporarily unavailable')
            res = original_run(*args)
            if args[:2] == ('pactl', 'get-default-source') and res == DSP: confirmed[0] = True
            return res
        def obj_down(kind, confirmed=confirmed, original_objects=original_objects):
            if confirmed[0]: raise RuntimeError('Pulse temporarily unavailable')
            return original_objects(kind)
        audio.run = run_down; audio.objects = obj_down
        try: m.reconcile(audio, saved)
        except RuntimeError as error: assert 'Pulse temporarily unavailable' in str(error), error
        else: raise AssertionError('Pulse outage must propagate: ' + mode)
        assert audio.default == DSP and audio.wp_exposed and audio.expose_calls == [True] and m.recheck['at'] is not None, mode
    # Pending .migrate with unlinked WP replacement hands unmuted capture off monitor to DSP,
    # respects hotplugged muted USB after exposure, and completes via legacy fallback if WP gives up.
    reset(); m.restored['record'] = directory / 'wp-retire-unlinked-dsp.restored'
    saved = wp_state_path('wp-retire-unlinked-dsp')
    m.set_migrating(saved)
    audio = WpAudio(default='headphones.monitor', linked=False)
    try: m.reconcile(audio, saved)
    except RuntimeError as error: assert 'did not become ready' in str(error), error
    else: raise AssertionError('unlinked WP replacement must fail')
    assert audio.default == DSP and audio.wp_exposed and not m.migrate_path(saved).exists()
    reset(); m.restored['record'] = directory / 'wp-retire-unlinked-hotplug.restored'
    saved = wp_state_path('wp-retire-unlinked-hotplug')
    m.set_migrating(saved)
    audio = WpAudio(default='headphones.monitor', linked=False)
    hotplugged = [False]
    original_run = audio.run
    def hotplug_after_expose(*args):
        if args == ('pactl', 'get-default-source') and audio.wp_exposed and not hotplugged[0]:
            hotplugged[0] = True
            audio.extra_sources.append(dict(name='usb-hotplug', ports=[], active_port=None, monitor_source='',
                                            properties={'priority.session': '5', 'device.class': 'sound'}, volume={}, mute=True))
            audio.default = 'usb-hotplug'
        return original_run(*args)
    audio.run = hotplug_after_expose
    try: m.reconcile(audio, saved)
    except RuntimeError: pass
    assert audio.default == 'usb-hotplug' and not audio.wp_exposed and not m.migrate_path(saved).exists()
    reset(); saved = wp_state_path('legacy-retire-migrate')
    m.set_migrating(saved)
    audio = Audio(existing=False, default='headphones.monitor')
    m.reconcile(audio, saved)
    assert audio.default == m.MAPPING and audio.probes == [m.MAPPING] and not m.migrate_path(saved).exists()
    # Transient route or save_state failure + legacy rollback must preserve pending .migrate and .fallback markers.
    for fail_point in ('route', 'save'):
        for kind in ('migrate', 'fallback'):
            reset(); saved = wp_state_path('legacy-' + fail_point + '-rollback-' + kind)
            if kind == 'migrate':
                m.set_migrating(saved); start_default = 'headphones.monitor'
            else:
                m.fallback_path(saved).write_text('usb-mic'); start_default = 'usb-mic'
            audio = LostDsp(existing=False, default=start_default); audio.inputs = [dict(usb)]
            original_route = audio.route
            original_objects = audio.objects
            fail_once = [True]
            if fail_point == 'route':
                audio.route = lambda: (_ for _ in ()).throw(RuntimeError('transient pw-dump failure'))
            else:
                def route_then_fail_save(original_route=original_route, audio=audio, original_objects=original_objects, fail_once=fail_once):
                    res = original_route()
                    def fail_save_objects(obj_kind):
                        if obj_kind == 'sources' and fail_once[0]:
                            fail_once[0] = False; raise RuntimeError('transient save_state query failure')
                        return original_objects(obj_kind)
                    audio.objects = fail_save_objects
                    return res
                audio.route = route_then_fail_save
            try: m.reconcile(audio, saved)
            except RuntimeError as error: assert 'transient' in str(error), error
            else: raise AssertionError(fail_point + ' failure must roll back')
            assert audio.default == start_default and not audio.existing
            assert (m.migrate_path(saved).exists() if kind == 'migrate' else m.claim(saved) == 'usb-mic'), (fail_point, kind)
            audio.route = original_route; audio.objects = original_objects
            m.reconcile(audio, saved)
            assert audio.default == m.MAPPING and not m.migrate_path(saved).exists() and m.claim(saved) is None
    # Legacy / virtual retirement in WP mode never selects the hidden DSP.
    reset(); m.restored['record'] = directory / 'wp-retire-virt.restored'
    saved = wp_state_path('wp-retire-virt')
    audio = WpAudio(default=m.MAPPING)
    audio.module = dict(VIRTUAL_MODULE)
    audio.remap_source = dict(obj(m.MAPPING, 45875, False), index=902)
    m.reconcile(audio, saved)
    assert audio.module is None and audio.default == m.MAPPING
    assert m.gain(audio.wp_mapping) == {'volume': [45875, 45875], 'mute': False}

    # 8. Outage recovery in WirePlumber mode: WP unloads loopback on DSP loss; mapper
    # leaves monitor for real input, restarts WirePlumber after grace, and returns on recovery.
    reset(); m.restored['record'] = directory / 'wp-outage.restored'
    saved = wp_state_path('wp-outage')
    audio = WpAudio(default=m.MAPPING)
    m.reconcile(audio, saved)
    assert m.seen_dsp['wp'] and m.seen_dsp['was_default_audible']
    audio.no_dsp = True; audio.default = 'headphones.monitor'
    audio.extra_sources.insert(0, dict(name='headphones.monitor', ports=[], active_port=None, monitor_source='headphones',
                                       properties={'priority.session': '1000', 'device.class': 'monitor'}, volume={}, mute=False))
    with mock.patch.object(m.time, 'monotonic', return_value=2000.0):
        try: m.reconcile(audio, saved)
        except m.Deferred: pass
        else: raise AssertionError('missing WP DSP must defer')
    assert audio.default == 'usb-mic' and m.claim(saved) == 'usb-mic' and m.mapping_index['value'] is None
    with mock.patch.object(m.time, 'monotonic', return_value=2000.0 + m.OUTAGE_GRACE + 1):
        try: m.reconcile(audio, saved)
        except m.Deferred: pass
    assert audio.restarts == 1 and not audio.notices
    audio.no_dsp = False
    m.reconcile(audio, saved)
    assert audio.default == m.MAPPING and m.claim(saved) is None and not audio.wp_exposed
    # Muting via save_state before WP DSP vanishes prevents handing off to an unmuted mic.
    audio.wp_mapping['mute'] = True
    m.reconcile(audio, saved, save_only=True)
    audio.no_dsp = True; audio.default = 'headphones.monitor'
    try: m.reconcile(audio, saved)
    except m.Deferred: pass
    assert audio.default == 'headphones.monitor' and m.claim(saved) is None
    # Outage leave_mapping must not displace a muted USB mic hotplugged during get-default-source.
    for with_claim in (False, True):
        reset(); m.restored['record'] = directory / ('wp-outage-hotplug-' + str(with_claim) + '.restored')
        saved = wp_state_path('wp-outage-hotplug-' + str(with_claim))
        audio = WpAudio(default=m.MAPPING)
        m.reconcile(audio, saved)
        if with_claim: m.fallback_path(saved).write_text('usb-mic')
        audio.no_dsp = True; audio.default = 'headphones.monitor'
        hotplugged = [False]
        original_run = audio.run
        def hotplug_on_outage(*args, hotplugged=hotplugged, audio=audio, original_run=original_run):
            if args == ('pactl', 'get-default-source') and not hotplugged[0]:
                hotplugged[0] = True
                audio.extra_sources.append(dict(name='usb-hotplug', ports=[], active_port=None, monitor_source='',
                                                properties={'priority.session': '5', 'device.class': 'sound'}, volume={}, mute=True))
                audio.default = 'usb-hotplug'
            return original_run(*args)
        audio.run = hotplug_on_outage
        try: m.reconcile(audio, saved)
        except m.Deferred: pass
        assert audio.default == 'usb-hotplug' and m.claim(saved) is None, ('outage must not replace hotplugged muted USB', with_claim)
    # DSP loss during readiness polling still persists observed live mute and prevents USB handover on next pass.
    reset(); m.restored['record'] = directory / 'wp-poll-dsp-loss.restored'
    saved = wp_state_path('wp-poll-dsp-loss')
    audio = WpAudio(default=m.MAPPING)
    m.reconcile(audio, saved)
    assert m.seen_dsp['was_default_audible'] is True
    audio.wp_mapping['mute'] = True; audio.wp_linked = False
    audio.pause = lambda: setattr(audio, 'no_dsp', True)
    try: m.reconcile(audio, saved)
    except RuntimeError as error: assert 'changed during setup' in str(error), error
    else: raise AssertionError('DSP loss during readiness polling must fail setup')
    assert m.seen_dsp['was_default_audible'] is False and json.loads(saved.read_text())['source']['mute'] is True
    audio.default = 'headphones.monitor'
    audio.extra_sources.insert(0, dict(name='headphones.monitor', ports=[], active_port=None, monitor_source='headphones',
                                       properties={'priority.session': '1000', 'device.class': 'monitor'}, volume={}, mute=False))
    try: m.reconcile(audio, saved)
    except m.Deferred: pass
    assert audio.default == 'headphones.monitor' and m.claim(saved) is None

    # Ignored set-default-source MAPPING during USB recovery keeps the fallback claim in both modes.
    reset(); m.restored['record'] = directory / 'wp-ignored-return.restored'
    saved = wp_state_path('wp-ignored-return')
    m.fallback_path(saved).write_text('usb-mic')
    class IgnoredReturnWp(WpAudio):
        def run(self, *args):
            if args[:2] == ('pactl', 'set-default-source') and args[2] == m.MAPPING:
                self.calls.append(args); return ''
            return super().run(*args)
    audio = IgnoredReturnWp(default='usb-mic')
    m.reconcile(audio, saved)
    assert audio.default == 'usb-mic' and m.claim(saved) == 'usb-mic', 'ignored WP return must preserve fallback claim'
    reset(); saved = wp_state_path('legacy-ignored-return')
    m.fallback_path(saved).write_text('usb-mic')
    audio = LostDsp(True, 'usb-mic'); audio.linked = {90: (21, 'existing'), 91: (22, 'existing')}
    audio.mapping = obj(m.MAPPING, 65536, False); audio.inputs = [dict(usb)]; audio.ignored = (m.MAPPING,)
    m.reconcile(audio, saved)
    assert audio.default == 'usb-mic' and m.claim(saved) == 'usb-mic', 'ignored legacy return must preserve fallback claim'

    # Muting a claimed USB fallback during signal() must NOT unmute capture onto stereo or drop claim (WP & legacy).
    reset(); m.restored['record'] = directory / 'wp-claim-mid-mute.restored'
    saved = wp_state_path('wp-claim-mid-mute')
    m.fallback_path(saved).write_text('usb-mic')
    audio = WpAudio(default='usb-mic')
    original_signal = audio.signal
    def mute_usb_wp(src):
        res = original_signal(src)
        audio.extra_sources[0]['mute'] = True
        return res
    audio.signal = mute_usb_wp
    m.reconcile(audio, saved)
    assert audio.default == 'usb-mic' and m.claim(saved) == 'usb-mic', 'muting claimed USB during WP signal() must keep muted USB and claim'
    reset(); saved = wp_state_path('legacy-claim-mid-mute')
    m.fallback_path(saved).write_text('usb-mic')
    audio = LostDsp(True, 'usb-mic'); audio.linked = {90: (21, 'existing'), 91: (22, 'existing')}
    audio.mapping = obj(m.MAPPING, 65536, False); audio.inputs = [dict(usb)]
    original_signal = audio.signal
    def mute_usb_legacy(src):
        res = original_signal(src)
        audio.inputs[0]['mute'] = True
        return res
    audio.signal = mute_usb_legacy
    m.reconcile(audio, saved)
    assert audio.default == 'usb-mic' and m.claim(saved) == 'usb-mic', 'muting claimed USB during legacy signal() must keep muted USB and claim'
    # Stale .fallback claim must NOT displace a newly hotplugged muted USB mic in either WP or legacy mode.
    reset(); m.restored['record'] = directory / 'wp-claim-hotplug-usb.restored'
    saved = wp_state_path('wp-claim-hotplug-usb')
    m.fallback_path(saved).write_text('usb-mic')
    audio = WpAudio(default='usb-mic')
    hotplugged = [False]
    original_run = audio.run
    def hotplug_claim_wp(*args):
        if args == ('pactl', 'get-default-source') and not hotplugged[0]:
            hotplugged[0] = True
            audio.extra_sources.append(dict(name='usb-hotplug', ports=[], active_port=None, monitor_source='',
                                            properties={'priority.session': '5', 'device.class': 'sound'}, volume={}, mute=True))
            audio.default = 'usb-hotplug'
        return original_run(*args)
    audio.run = hotplug_claim_wp
    m.reconcile(audio, saved)
    assert audio.default == 'usb-hotplug' and m.claim(saved) is None, 'stale WP claim must not displace hotplugged muted USB'
    reset(); saved = wp_state_path('legacy-claim-hotplug-usb')
    m.fallback_path(saved).write_text('usb-mic')
    audio = LostDsp(True, 'usb-mic'); audio.linked = {90: (21, 'existing'), 91: (22, 'existing')}
    audio.mapping = obj(m.MAPPING, 65536, False); audio.inputs = [dict(usb)]
    hotplugged = [False]
    original_run = audio.run
    def hotplug_claim_legacy(*args):
        if args == ('pactl', 'get-default-source') and not hotplugged[0]:
            hotplugged[0] = True
            audio.inputs.append(dict(name='usb-hotplug', ports=[], active_port=None, monitor_source='',
                                     properties={'priority.session': '5', 'device.class': 'sound'}, volume={}, mute=True))
            audio.default = 'usb-hotplug'
        return original_run(*args)
    audio.run = hotplug_claim_legacy
    m.reconcile(audio, saved)
    assert audio.default == 'usb-hotplug' and m.claim(saved) is None, 'stale legacy claim must not displace hotplugged muted USB'

    # 9. Live upgrade transition: independent of Installed.pending (which the old watcher
    # clears before reloading), asahi-mic-map.conf without WP metadata triggers one restart.
    conf_dir = directory / 'wp-conf.d'; conf_dir.mkdir()
    (conf_dir / m.WP_CONF_NAME).write_text('# test\n')
    with mock.patch.object(m, 'WIREPLUMBER_CONF', conf_dir):
        reset(); upg_record = directory / 'wp-upgrade.record'; m.wp_upgrade['record'] = upg_record
        saved = wp_state_path('wp-upgrade')
        audio = Audio(True, m.MAPPING); audio.linked = {90: (21, 'existing'), 91: (22, 'existing')}
        audio.mapping = obj(m.MAPPING, 39321, False)
        assert not m.installed['pending'], 'simulates old watcher already clearing Installed.pending before execv'
        m.reconcile(audio, saved)
        assert audio.restarts == 1 and m.wp_upgrade['done'] and upg_record.exists()
        assert json.loads(saved.read_text()) == {'source': {'volume': [39321, 39321], 'mute': False}}
        # Even after a watcher reload, done=True prevents a second restart in the same session.
        m.wp_upgrade.update(loaded=False, done=False, retry_at=None, signature=None)
        m.reconcile(audio, saved)
        assert audio.restarts == 1, 'live-upgrade activation must run at most once per config signature'
        # Consecutive deferred restarts keep scheduling the new future retry via outage_due().
        reset(); m.wp_upgrade['record'] = directory / 'wp-upgrade-defer.record'
        class DeferredUpgrade(Audio):
            def restart_session_manager(self, reason): self.restarts += 1; return m.DEFERRED
        audio = DeferredUpgrade(default=DSP)
        with mock.patch.object(m.time, 'monotonic', return_value=3000.0):
            m.reconcile(audio, wp_state_path('wp-upgrade-defer'))
            assert m.outage_due() == 30.0
        assert audio.restarts == 1 and not m.wp_upgrade['done'] and m.wp_upgrade['retry_at'] == 3030.0
        assert audio.default == m.MAPPING, 'legacy fallback keeps working while WirePlumber restart is deferred'
        with mock.patch.object(m.time, 'monotonic', return_value=3030.0):
            m.reconcile(audio, wp_state_path('wp-upgrade-defer2'))
            assert m.wp_upgrade['retry_at'] == 3060.0 and m.outage_due() == 30.0, 'consecutive deferral must advance recheck past expired deadline'
        # When omarchy-asahi-mic.lua IS loaded in WP (wp_state present with loopback=False),
        # do NOT treat it as an unactivated live upgrade.
        reset(); m.wp_upgrade['record'] = directory / 'wp-upgrade-loaded.record'
        class LoadedNoLoopback(Audio):
            def graph(self):
                return super().graph() + [dict(id=41, type='PipeWire:Interface:Metadata', props={'metadata.name': 'default'},
                                               metadata=[dict(subject=0, key=m.DSP_META, type='Spa:String:JSON',
                                                              value=dict(name=DSP, exposed=True, loopback=False, linked=False, generation=1))])]
        audio = LoadedNoLoopback(default=DSP)
        m.reconcile(audio, wp_state_path('wp-upgrade-loaded'))
        assert audio.restarts == 0 and audio.default == m.MAPPING
    reset()
print('ok - WirePlumber in-daemon loopback hides the DSP, exports it only for fallback, and avoids the muted-default trap')

# Staging verification for WirePlumber config and Lua script.
with tempfile.TemporaryDirectory() as temporary:
    stage = Path(temporary) / 'stage'
    subprocess.run([str(root / 'install'), str(stage)], check=True)
    wp_conf = stage / 'usr/share/wireplumber/wireplumber.conf.d/asahi-mic-map.conf'
    wp_lua = stage / 'usr/share/wireplumber/scripts/node/omarchy-asahi-mic.lua'
    assert wp_conf.is_file() and wp_lua.is_file(), 'WirePlumber mic loopback files must be staged'
    conf_text = wp_conf.read_text()
    assert 'node/omarchy-asahi-mic.lua' in conf_text and 'metadata.default' in conf_text
    assert 'support.standard-event-source' in conf_text and 'hooks.omarchy.asahi-mic = required' in conf_text
    lua_text = wp_lua.read_text()
    assert 'libpipewire-module-loopback' in lua_text and 'Stream/Input/Audio/Internal' in lua_text
    assert 'default-nodes/omarchy-skip-hidden-dsp' in lua_text and 'omarchy.asahi-mic.expose' in lua_text
print('ok - WirePlumber mic loopback config and Lua script stage cleanly')

unit = (root / 'vendor/systemd/user/omarchy-asahi-mic.service').read_text()
assert '--watch' in unit and 'PartOf=graphical-session.target' in unit
assert 'PartOf=pipewire.service' not in unit and 'After=graphical-session.target' not in unit
print('ok - transactional Asahi mapping preserves choices/gain, rolls back failures and recovers lifecycle loss')
print('ok - the mapping is a typed stereo remap source that replaces the 0.1.2 virtual source on upgrade')
print('ok - the watcher subscribes before each pass, so a late DSP is mapped, and runs its program once an upgrade replaced it')
PY

# Execute the actual WirePlumber Lua policy under a lightweight mocked runtime
# to verify permission ordering, sandbox preservation, stale waiting proxies,
# AUX0 activation failure retries, capture-loss recovery, and default/linking filters.
lua - "$ROOT/share/wireplumber/scripts/node/omarchy-asahi-mic.lua" <<'LUA'
local script_path = assert(arg[1])
local hooks = {}
local clients = {}
local client_cbs = {}
local ports = {}
local links = {}
local session_items = {}
local metadata = {}
local rescans = {}
local loaded_modules = {}
local created_links = {}
local fail_next_link_activate = 0
local own_bound_id = 10

local function unwrap_json(val)
  if type(val) ~= "table" then return val end
  if val._is_json then return unwrap_json(val._v) end
  local out = {}
  for k, v in pairs(val) do out[k] = unwrap_json(v) end
  return out
end
local function make_json(val)
  local obj = { _is_json = true, _v = val }
  function obj:get_data() return unwrap_json(self._v) end
  function obj:parse() return unwrap_json(self._v) end
  function obj:to_string()
    if type(self._v) == "table" then
      local keys = {}
      for k in pairs(self._v) do table.insert(keys, k) end
      table.sort(keys)
      local parts = {}
      for _, k in ipairs(keys) do
        local v = self._v[k]
        local vs = type(v) == "string" and ('"' .. v .. '"') or tostring(v)
        table.insert(parts, '"' .. tostring(k) .. '":' .. vs)
      end
      return "{" .. table.concat(parts, ",") .. "}"
    end
    return tostring(self._v)
  end
  return obj
end
Json = { Object = make_json, Array = make_json }
Pod = {
  Object = function(t) return { _pod_type = "Object", _spec = t } end,
  Array = function(t) return { _pod_type = "Array", _items = t } end,
}
Feature = { Proxy = { BOUND = 1 } }
local warnings = {}
Log = { open_topic = function()
  return {
    info = function() end,
    warning = function(_, msg) table.insert(warnings, tostring(msg)) end,
    debug = function() end,
  }
end }
Core = { get_own_bound_id = function() return own_bound_id end }
Plugin = { find = function(name)
  if name == "standard-event-source" then
    return { call = function(_, op, ctx) table.insert(rescans, ctx) end }
  end
end }
Constraint = function(t) return t end
Interest = function(t) return t end
EventInterest = function(t) return t end
SimpleEventHook = function(def)
  return { register = function() hooks[def.name] = def end }
end
ObjectManager = function()
  local om = {}
  function om:connect(sig, cb) client_cbs[sig] = cb end
  function om:activate() end
  function om:iterate()
    local i = 0
    return function() i = i + 1; return clients[i] end
  end
  function om:lookup(q)
    for _, c in ipairs(clients) do
      if c["bound-id"] == q[1][3] then return c end
    end
    return nil
  end
  return om
end
LocalModule = function(name, args)
  local mod = { name = name, args = args, unloaded = false }
  function mod:unload() self.unloaded = true end
  table.insert(loaded_modules, mod)
  return mod
end
Link = function(factory, props)
  local created_link = { id = 900 + #created_links + 1, properties = props, destroyed = false }
  function created_link:request_destroy() self.destroyed = true end
  function created_link:activate(_, cb)
    if fail_next_link_activate > 0 then
      fail_next_link_activate = fail_next_link_activate - 1
      if cb then cb(self, "activation failed") end
    elseif cb then
      cb(self, nil)
    end
  end
  table.insert(created_links, created_link)
  return created_link
end

local md_obj = {
  find = function(_, subj, key) return metadata[subj .. ":" .. key] end,
  set = function(_, subj, key, _, val) metadata[subj .. ":" .. key] = val end,
}
local function iter_list(list)
  return {
    iterate = function()
      local i = 0
      return function() i = i + 1; return list[i] end
    end,
    lookup = function(_, q)
      for _, item in ipairs(list) do
        local ok = true
        for _, c in ipairs(q) do
          if type(c) == "table" and tostring(item.properties[c[1]]) ~= tostring(c[3]) then ok = false end
        end
        if ok then return item end
      end
      return nil
    end,
  }
end
package.preload["common-utils"] = function()
  return {
    get_default_metadata_object = function() return md_obj end,
    parseParam = function(param, id)
      local parsed = param and param:parse()
      if parsed and parsed.pod_type == "Object" and parsed.object_id == id then
        return parsed.properties
      end
      return nil
    end,
    get_object_manager = function(kind)
      if kind == "port" then return iter_list(ports) end
      if kind == "link" then return iter_list(links) end
      if kind == "session-item" then return iter_list(session_items) end
      return nil
    end,
  }
end
package.preload["linking-utils"] = function()
  return {
    lookupLink = function() return nil end,
    get_flags = function() return {} end,
    unwrap_select_target_event = function(_, ev)
      return nil, nil, ev._si, ev._si_props, ev._si_flags, ev._target
    end,
  }
end

assert(loadfile(script_path))()

local function make_client(id, bound_id, props)
  local c = { id = id, ["bound-id"] = bound_id, properties = props, perms = {} }
  function c:update_permissions(t)
    for k, v in pairs(t) do self.perms[k] = v end
  end
  table.insert(clients, c)
  client_cbs["object-added"](nil, c)
  return c
end
local function fire(hook_name, ev)
  hooks[hook_name].execute(ev)
end
local function simple_ev(subject, props, data)
  local e = { _subject = subject, _props = props or {}, _data = data or {}, stopped = false }
  function e:get_subject() return self._subject end
  function e:get_properties() return self._props end
  function e:get_data(k) return self._data[k] end
  function e:set_data(k, v) self._data[k] = v end
  function e:stop_processing() self.stopped = true end
  return e
end

-- 1. Permission ordering: same-process helper arrives before own client, gets repaired once own client arrives.
local helper = make_client(1, 20, { ["pipewire.sec.pid"] = "500" })
local pulse = make_client(2, 30, { ["pipewire.sec.pid"] = "600", ["pipewire.access"] = "unrestricted", ["pipewire.access.effective"] = "unrestricted" })
local restricted = make_client(3, 31, { ["pipewire.sec.pid"] = "601", ["pipewire.access"] = "restricted" })
local flatpak_eff = make_client(4, 32, { ["pipewire.sec.pid"] = "602", ["pipewire.access"] = "unrestricted", ["pipewire.access.effective"] = "flatpak" })
local flatpak_mgr = make_client(7, 33, { ["pipewire.sec.pid"] = "603", ["pipewire.access"] = "default", ["pipewire.access.effective"] = "flatpak-manager" })
local unknown_access = make_client(8, 34, { ["pipewire.sec.pid"] = "604" })
local wp_sub = make_client(5, 11, { ["wireplumber.daemon"] = "true", ["pipewire.sec.pid"] = "500" })
local dsp_node = { id = 100, ["bound-id"] = 100, properties = {
  ["node.name"] = "effect_output.j416-mic", ["media.class"] = "Audio/Source",
  ["media.name"] = "MacBook Pro J416 Microphone", ["client.id"] = "11",
}}
fire("node/omarchy-asahi-mic-node-added", simple_ev(dsp_node))
assert(loaded_modules[1].args["capture.props"]["target.object"] == "effect_output.j416-mic", "missing object.serial must fall back to node.name")
assert(helper.perms[100] == "-", "helper without daemon flag temporarily denied before own client known")
assert(pulse.perms[100] == "-" and restricted.perms[100] == "-" and flatpak_eff.perms[100] == "-" and flatpak_mgr.perms[100] == "-" and unknown_access.perms[100] == "-")
assert(wp_sub.perms[100] == nil, "daemon client never denied")
-- Own client arrives: same-process helper must immediately be repaired to "all".
local wp_main = make_client(6, 10, { ["wireplumber.daemon"] = "true", ["pipewire.sec.pid"] = "500" })
assert(helper.perms[100] == "all", "same-process client must be repaired once ownPid is known")
assert(pulse.perms[100] == "-", "external clients stay hidden")

-- 2. Exposure respects WirePlumber's effective access classification and select-access re-hides DSP.
local custom_cfg = make_client(10, 35, { ["pipewire.sec.pid"] = "605", ["pipewire.access"] = "unrestricted" })
fire("client/omarchy-asahi-mic-access", simple_ev(custom_cfg, {}, { ["default-permissions"] = "rx" }))
assert(custom_cfg.perms[100] == "-", "select-access hook must re-hide DSP after apply-access")
metadata["0:omarchy.asahi-mic.expose"] = "true"
fire("metadata/omarchy-asahi-mic-metadata", simple_ev(md_obj))
assert(pulse.perms[100] == "all", pulse.perms[100])
assert(flatpak_mgr.perms[100] == "all", "effective flatpak-manager must get all: " .. tostring(flatpak_mgr.perms[100]))
assert(restricted.perms[100] == "rx", restricted.perms[100])
assert(flatpak_eff.perms[100] == "rx", "raw unrestricted with effective flatpak must get rx, not all: " .. tostring(flatpak_eff.perms[100]))
assert(custom_cfg.perms[100] == "rx", "configured default-permissions must be preserved: " .. tostring(custom_cfg.perms[100]))
assert(unknown_access.perms[100] == "-", "client with absent access property must not be elevated: " .. tostring(unknown_access.perms[100]))
-- Reversed permission ordering: unknown-access client hidden, DSP exposed, then select-access resolves rx;
-- and default-access client provisionally restored to all, then select-access reconciles down to rx.
local prov_default = make_client(11, 36, { ["pipewire.sec.pid"] = "606", ["pipewire.access"] = "default" })
metadata["0:omarchy.asahi-mic.expose"] = nil
fire("metadata/omarchy-asahi-mic-metadata", simple_ev(md_obj))
assert(prov_default.perms[100] == "-")
metadata["0:omarchy.asahi-mic.expose"] = "true"
fire("metadata/omarchy-asahi-mic-metadata", simple_ev(md_obj))
assert(prov_default.perms[100] == "all", "provisional default gets all before select-access")
fire("client/omarchy-asahi-mic-access", simple_ev(unknown_access, {}, { ["default-permissions"] = "rx" }))
assert(unknown_access.perms[100] == "rx", "unresolved hidden client must reconcile once select-access resolves while exposed: " .. tostring(unknown_access.perms[100]))
fire("client/omarchy-asahi-mic-access", simple_ev(prov_default, {}, { ["default-permissions"] = "rx" }))
assert(prov_default.perms[100] == "rx", "provisionally restored client must reconcile down to rx on select-access: " .. tostring(prov_default.perms[100]))
metadata["0:omarchy.asahi-mic.expose"] = nil
fire("metadata/omarchy-asahi-mic-metadata", simple_ev(md_obj))
assert(pulse.perms[100] == "-" and restricted.perms[100] == "-" and flatpak_mgr.perms[100] == "-" and unknown_access.perms[100] == "-" and prov_default.perms[100] == "-")

-- 3. Default-node filtering skips hidden DSP and keeps other sources.
local dn_ev = simple_ev(nil, { ["default-node.type"] = "audio.source" }, {
  ["available-nodes"] = make_json({ { ["node.name"] = "effect_output.j416-mic" }, { ["node.name"] = "omarchy_asahi_mic" } }),
})
fire("default-nodes/omarchy-skip-hidden-dsp", dn_ev)
assert(#dn_ev:get_data("available-nodes"):parse() == 1)
assert(dn_ev:get_data("available-nodes"):parse()[1]["node.name"] == "omarchy_asahi_mic")

-- 4. Direct client target pointing at hidden DSP is turned away; own capture is allowed.
local cap_node = { id = 200, ["bound-id"] = 200, properties = {
  ["node.name"] = "input.omarchy_asahi_mic", ["omarchy.asahi-mic.owner"] = "wireplumber",
  ["omarchy.asahi-mic.generation"] = "1", ["client.id"] = "10",
}}
fire("node/omarchy-asahi-mic-node-added", simple_ev(cap_node))
local target_dsp = { properties = { ["node.id"] = "100" } }
local app_si = { get_associated_proxy = function() return { ["bound-id"] = 300, properties = { ["node.name"] = "pw-record" } } end }
local app_ev = { _si = app_si, _si_props = {}, _si_flags = { has_defined_target = true }, _target = target_dsp,
                 set_data = function(self, k, v) self["_" .. k] = v end, stop_processing = function() end }
fire("linking/omarchy-asahi-mic-defined-target", app_ev)
assert(app_ev._target == nil and app_ev._si_flags.has_defined_target == false)
local cap_si = { get_associated_proxy = function() return cap_node end }
local cap_ev = { _si = cap_si, _si_props = {}, _si_flags = {}, _target = target_dsp,
                 set_data = function(self, k, v) self["_" .. k] = v end, stop_processing = function() end }
fire("linking/omarchy-asahi-mic-defined-target", cap_ev)
assert(cap_ev._target == target_dsp)

-- 5. AUX0 async activation failure clears extra_link and retries up to MAX_EXTRA_LINK_ATTEMPTS.
ports = {
  { id = 501, ["bound-id"] = 501, properties = { ["node.id"] = "100", ["port.name"] = "capture_AUX0" } },
  { id = 502, ["bound-id"] = 502, properties = { ["node.id"] = "200", ["port.name"] = "input_FL" } },
  { id = 503, ["bound-id"] = 503, properties = { ["node.id"] = "200", ["port.name"] = "input_FR" } },
}
links = {
  { id = 601, state = "active", properties = { ["link.output.node"] = "100", ["link.output.port"] = "501", ["link.input.node"] = "200", ["link.input.port"] = "502" },
    connect = function() end, request_destroy = function() end },
}
fail_next_link_activate = 2
fire("node/omarchy-asahi-mic-ports", simple_ev(ports[1], { ["event.type"] = "port-added" }))
assert(#created_links == 3, "two failed activations must retry and succeed on 3rd attempt, got " .. tostring(#created_links))
assert(metadata["0:omarchy.asahi-mic.dsp"]:find('"linked":false', 1, true), "must stay unlinked before FR link is active")
table.insert(links, { id = 603, state = "active", properties = { ["link.output.node"] = "100", ["link.output.port"] = "501", ["link.input.node"] = "200", ["link.input.port"] = "503" },
  connect = function() end, request_destroy = function() end })
fire("node/omarchy-asahi-mic-links", simple_ev(links[2], { ["event.type"] = "link-added" }))
assert(metadata["0:omarchy.asahi-mic.dsp"]:find('"linked":true', 1, true), "must publish linked=true once FL and FR are both active")
-- MONO -> stereo-negotiated FL/FR capture also links FR so both channels become ready.
ports[1] = { id = 504, ["bound-id"] = 504, properties = { ["node.id"] = "100", ["port.name"] = "capture_MONO" } }
links = {
  { id = 602, state = "active", properties = { ["link.output.node"] = "100", ["link.output.port"] = "504", ["link.input.node"] = "200", ["link.input.port"] = "502" },
    connect = function() end, request_destroy = function() end },
}
local before_mono_links = #created_links
fire("node/omarchy-asahi-mic-ports", simple_ev(ports[1], { ["event.type"] = "port-added" }))
assert(#created_links == before_mono_links + 1, "stereo-negotiated capture_MONO must also create FR extra link")
assert(metadata["0:omarchy.asahi-mic.dsp"]:find('"linked":false', 1, true))
table.insert(links, { id = 604, state = "active", properties = { ["link.output.node"] = "100", ["link.output.port"] = "504", ["link.input.node"] = "200", ["link.input.port"] = "503" },
  connect = function() end, request_destroy = function() end })
fire("node/omarchy-asahi-mic-links", simple_ev(links[2], { ["event.type"] = "link-added" }))
assert(metadata["0:omarchy.asahi-mic.dsp"]:find('"linked":true', 1, true))

-- 6. Capture removal reloads loopback once (generation 2), then second removal unloads and exposes DSP.
assert(#loaded_modules == 1)
fire("node/omarchy-asahi-mic-node-removed", simple_ev({ id = 200 }))
assert(#loaded_modules == 2 and loaded_modules[1].unloaded and not loaded_modules[2].unloaded, "first capture loss reloads loopback")
local cap_node2 = { id = 201, ["bound-id"] = 201, properties = {
  ["node.name"] = "input.omarchy_asahi_mic", ["omarchy.asahi-mic.owner"] = "wireplumber",
  ["omarchy.asahi-mic.generation"] = "2", ["client.id"] = "10",
}}
fire("node/omarchy-asahi-mic-node-added", simple_ev(cap_node2))
fire("node/omarchy-asahi-mic-node-removed", simple_ev({ id = 201 }))
assert(loaded_modules[2].unloaded, "second capture loss unloads loopback")
assert(pulse.perms[100] == "all", "unloaded loopback must expose DSP to unrestricted clients")
assert(metadata["0:omarchy.asahi-mic.dsp"]:find('"loopback":false', 1, true), metadata["0:omarchy.asahi-mic.dsp"])
assert(metadata["0:omarchy.asahi-mic.dsp"]:find('"exposed":true', 1, true), metadata["0:omarchy.asahi-mic.dsp"])

-- 7. Stale waiting DSP, port-added, and link-added proxies with nil properties must not throw.
local stale = { id = 777, ["bound-id"] = 777, properties = {
  ["node.name"] = "effect_output.j416-mic", ["media.class"] = "Audio/Source", ["client.id"] = "999",
}}
fire("node/omarchy-asahi-mic-node-added", simple_ev(stale))
stale.properties = nil
make_client(9, 999, { ["wireplumber.daemon"] = "true", ["pipewire.sec.pid"] = "500" })
fire("node/omarchy-asahi-mic-ports", simple_ev({ id = 778, properties = nil }, { ["event.type"] = "port-added" }))
fire("node/omarchy-asahi-mic-links", simple_ev({ id = 779, properties = nil }, { ["event.type"] = "link-added" }))

-- 8. Overlapping trusted DSP lifetimes: non-active DSP stays hidden and purged
-- even while the active DSP is exposed, and removing B re-adopts A cleanly.
local dsp_a = { id = 801, ["bound-id"] = 801, properties = {
  ["node.name"] = "effect_output.j416-mic", ["media.class"] = "Audio/Source",
  ["media.name"] = "MacBook Pro J416 Microphone", ["client.id"] = "11",
  ["object.serial"] = "8001",
}}
local dsp_b = { id = 802, ["bound-id"] = 802, properties = {
  ["node.name"] = "effect_output.j416-mic", ["media.class"] = "Audio/Source",
  ["media.name"] = "MacBook Pro J416 Microphone", ["client.id"] = "11",
  ["object.serial"] = "8002",
}}
fire("node/omarchy-asahi-mic-node-removed", simple_ev({ id = 100 }))
metadata["0:omarchy.asahi-mic.expose"] = "true"
fire("node/omarchy-asahi-mic-node-added", simple_ev(dsp_a))
assert(loaded_modules[#loaded_modules].args["capture.props"]["target.object"] == "8001", "prefer object.serial for unambiguous target.object")
assert(pulse.perms[801] == nil or pulse.perms[801] == "all")
local direct_a = { id = 650, state = "active", destroyed = false,
  properties = { ["link.output.node"] = "801", ["link.output.port"] = "501", ["link.input.node"] = "300", ["link.input.port"] = "301" },
  connect = function() end, request_destroy = function(self) self.destroyed = true end }
links = { direct_a }
local mods_before_b = #loaded_modules
fire("node/omarchy-asahi-mic-node-added", simple_ev(dsp_b))
assert(#loaded_modules == mods_before_b + 1)
assert(loaded_modules[#loaded_modules].args["capture.props"]["target.object"] == "8002", "active DSP B must target B's object.serial")
assert(pulse.perms[801] == "-", "non-active DSP A must be hidden once DSP B becomes active, even while exposed")
assert(direct_a.destroyed, "direct link to non-active DSP A must be purged once B takes over")
-- While B is exposed and A is hidden: new client gets '-' on A (not B), target to A is cleared, B is allowed.
local late_client = make_client(12, 37, { ["pipewire.sec.pid"] = "607", ["pipewire.access"] = "unrestricted", ["pipewire.access.effective"] = "unrestricted" })
assert(late_client.perms[801] == "-" and late_client.perms[802] == nil)
local target_a = { properties = { ["node.id"] = "801" } }
local target_b = { properties = { ["node.id"] = "802" } }
local ev_a = { _si = app_si, _si_props = {}, _si_flags = { has_defined_target = true }, _target = target_a,
               set_data = function(self, k, v) self["_" .. k] = v end, stop_processing = function() end }
fire("linking/omarchy-asahi-mic-defined-target", ev_a)
assert(ev_a._target == nil and ev_a._si_flags.has_defined_target == false, "target to hidden DSP A must be cleared")
local ev_b = { _si = app_si, _si_props = {}, _si_flags = { has_defined_target = true }, _target = target_b,
               set_data = function(self, k, v) self["_" .. k] = v end, stop_processing = function() end }
fire("linking/omarchy-asahi-mic-defined-target", ev_b)
assert(ev_b._target == target_b, "target to exposed active DSP B must remain allowed")
local dn_ov = simple_ev(nil, { ["default-node.type"] = "audio.source" }, {
  ["available-nodes"] = make_json({
    { ["object.id"] = "801", ["node.name"] = "effect_output.j416-mic" },
    { ["object.id"] = "802", ["node.name"] = "effect_output.j416-mic" },
  }),
})
fire("default-nodes/omarchy-skip-hidden-dsp", dn_ov)
assert(#dn_ov:get_data("available-nodes"):parse() == 1 and dn_ov:get_data("available-nodes"):parse()[1]["object.id"] == "802")
-- Clearing exposure hides BOTH A and B and restricts new clients on both.
metadata["0:omarchy.asahi-mic.expose"] = nil
fire("metadata/omarchy-asahi-mic-metadata", simple_ev(md_obj))
assert(pulse.perms[801] == "-" and pulse.perms[802] == "-")
local late_client2 = make_client(13, 38, { ["pipewire.sec.pid"] = "608", ["pipewire.access"] = "unrestricted", ["pipewire.access.effective"] = "unrestricted" })
assert(late_client2.perms[801] == "-" and late_client2.perms[802] == "-")
-- Removing B re-adopts A cleanly and retains A's hidden-client tracking.
fire("node/omarchy-asahi-mic-node-removed", simple_ev({ id = 802 }))
assert(#loaded_modules == mods_before_b + 2 and not loaded_modules[#loaded_modules].unloaded, "removing DSP B must re-adopt live DSP A with a loopback")
assert(loaded_modules[#loaded_modules].args["capture.props"]["target.object"] == "8001", "re-adopted DSP A must target A's object.serial")
assert(metadata["0:omarchy.asahi-mic.dsp"] ~= nil and metadata["0:omarchy.asahi-mic.dsp"]:find('"loopback":true', 1, true))
metadata["0:omarchy.asahi-mic.expose"] = "true"
fire("metadata/omarchy-asahi-mic-metadata", simple_ev(md_obj))
assert(pulse.perms[801] == "all" and late_client2.perms[801] == "all", "re-adopted DSP A must restore permissions on expose")
fire("node/omarchy-asahi-mic-node-removed", simple_ev({ id = 801 }))
assert(metadata["0:omarchy.asahi-mic.dsp"] == nil)

-- 9. Hidden DSP volume normalization holds non-zero, unmuted hidden DSP at unity
--    whenever the loopback is linked and the DSP is hidden (even when another source is default).
local function make_dsp_with_props(id, serial, initial_props)
  local state = {
    channelVolumes = initial_props.channelVolumes,
    mute = initial_props.mute,
    volume = initial_props.volume,
    writes = {},
    fail_read = false,
    fail_write = false,
  }
  local node = {
    id = id,
    ["bound-id"] = id,
    _state = state,
    properties = {
      ["node.name"] = "effect_output.j604-mic",
      ["media.class"] = "Audio/Source",
      ["media.name"] = "MacBook Pro J604 Microphone",
      ["client.id"] = "11",
      ["object.serial"] = tostring(serial),
    },
  }
  function node:iterate_params(kind)
    if state.fail_read then
      error("iterate_params failed")
    end
    local done = false
    -- WirePlumber returns the iterator and its state separately.
    return function(context)
      assert(context == state, "missing WirePlumber iterator state")
      if done or kind ~= "Props" then return nil end
      done = true
      return {
        parse = function()
          return {
            pod_type = "Object",
            object_id = "Props",
            properties = {
              channelVolumes = state.channelVolumes,
              mute = state.mute,
              volume = state.volume,
            },
          }
        end,
      }
    end, state
  end
  function node:set_param(kind, pod)
    if state.fail_write then
      error("set_param failed")
    end
    assert(kind == "Props" and pod._pod_type == "Object")
    assert(pod._spec[1] == "Spa:Pod:Object:Param:Props" and pod._spec[2] == "Props")
    assert(pod._spec.mute == nil, "DSP mute must never be written")
    local arr = pod._spec.channelVolumes
    assert(arr and arr._pod_type == "Array" and arr._items[1] == "Spa:Float")
    local vols = {}
    for i = 2, #arr._items do
      table.insert(vols, arr._items[i])
    end
    table.insert(state.writes, vols)
    state.channelVolumes = vols
  end
  return node
end

metadata["0:omarchy.asahi-mic.expose"] = nil
metadata["0:default.audio.source"] = '{"name":"alsa_input.usb-mic"}'
local dsp_v = make_dsp_with_props(901, 9001, { channelVolumes = { 0.343 }, mute = false, volume = 1.0 })
fire("node/omarchy-asahi-mic-node-added", simple_ev(dsp_v))
assert(#dsp_v._state.writes == 0, "must not normalize before loopback is linked")
local cap_v = { id = 902, ["bound-id"] = 902, properties = {
  ["node.name"] = "input.omarchy_asahi_mic", ["omarchy.asahi-mic.owner"] = "wireplumber",
  ["omarchy.asahi-mic.generation"] = tostring(loaded_modules[#loaded_modules].args["capture.props"]["omarchy.asahi-mic.generation"]),
  ["client.id"] = "10",
}}
ports = {
  { id = 911, ["bound-id"] = 911, properties = { ["node.id"] = "901", ["port.name"] = "capture_MONO" } },
  { id = 912, ["bound-id"] = 912, properties = { ["node.id"] = "902", ["port.name"] = "input_MONO" } },
}
links = {
  { id = 921, state = "active", properties = { ["link.output.node"] = "901", ["link.output.port"] = "911", ["link.input.node"] = "902", ["link.input.port"] = "912" },
    connect = function() end, request_destroy = function() end },
}
-- Once hidden and linked, normalizes 0.343 -> 1.0 even while a USB mic is default.audio.source.
fire("node/omarchy-asahi-mic-node-added", simple_ev(cap_v))
assert(#dsp_v._state.writes == 1 and #dsp_v._state.writes[1] == 1 and dsp_v._state.writes[1][1] == 1.0,
  "hidden linked 0.343 DSP must normalize to unity even when another input is default")
-- Re-firing Props change at unity does not rewrite.
fire("node/omarchy-asahi-mic-props", simple_ev(dsp_v))
assert(#dsp_v._state.writes == 1, "already-unity DSP must not trigger redundant set_param")

-- Multi-channel non-zero unmuted DSP normalizes all channels to unity without writing mute.
dsp_v._state.channelVolumes = { 0.343, 0.5 }
fire("node/omarchy-asahi-mic-props", simple_ev(dsp_v))
assert(#dsp_v._state.writes == 2 and #dsp_v._state.writes[2] == 2 and dsp_v._state.writes[2][1] == 1.0 and dsp_v._state.writes[2][2] == 1.0)

-- Muted, unknown-mute, all-zero, scalar-zero, and missing-props DSP states stay untouched and quiet.
local warns_before_quiet = #warnings
dsp_v._state.channelVolumes = { 0.343 }; dsp_v._state.mute = true
fire("node/omarchy-asahi-mic-props", simple_ev(dsp_v))
assert(#dsp_v._state.writes == 2, "muted DSP must never be touched")

dsp_v._state.channelVolumes = { 0.343 }; dsp_v._state.mute = nil
fire("node/omarchy-asahi-mic-props", simple_ev(dsp_v))
assert(#dsp_v._state.writes == 2, "DSP with unknown mute must fail closed")

dsp_v._state.channelVolumes = { 0.0 }; dsp_v._state.mute = false
fire("node/omarchy-asahi-mic-props", simple_ev(dsp_v))
assert(#dsp_v._state.writes == 2, "all-zero user-silenced DSP must never be raised")

dsp_v._state.channelVolumes = { 0.343 }; dsp_v._state.mute = false; dsp_v._state.volume = 0.0
fire("node/omarchy-asahi-mic-props", simple_ev(dsp_v))
assert(#dsp_v._state.writes == 2, "scalar-zero volume DSP must fail closed")
dsp_v._state.volume = 1.0

dsp_v._state.channelVolumes = nil
fire("node/omarchy-asahi-mic-props", simple_ev(dsp_v))
assert(#dsp_v._state.writes == 2, "missing channelVolumes must stay untouched")
assert(#warnings == warns_before_quiet, "muted, zero and missing props must stay quiet")

-- Exposed fallback DSP is left untouched; hiding again re-normalizes non-zero unmuted DSP.
metadata["0:omarchy.asahi-mic.expose"] = "true"
fire("metadata/omarchy-asahi-mic-metadata", simple_ev(md_obj, { ["event.subject.key"] = "omarchy.asahi-mic.expose" }))
dsp_v._state.channelVolumes = { 0.5 }
fire("node/omarchy-asahi-mic-props", simple_ev(dsp_v))
assert(#dsp_v._state.writes == 2, "exposed fallback DSP must remain untouched")
metadata["0:omarchy.asahi-mic.expose"] = nil
fire("metadata/omarchy-asahi-mic-metadata", simple_ev(md_obj, { ["event.subject.key"] = "omarchy.asahi-mic.expose" }))
assert(#dsp_v._state.writes == 3 and dsp_v._state.writes[3][1] == 1.0, "hiding linked DSP must restore unity")

-- iterate_params and set_param failures log warnings naming dsp.name and the error without throwing.
local warns_before_err = #warnings
dsp_v._state.channelVolumes = { 0.343 }
dsp_v._state.fail_read = true
fire("node/omarchy-asahi-mic-props", simple_ev(dsp_v))
assert(#dsp_v._state.writes == 3, "iterate_params error must not write")
assert(#warnings == warns_before_err + 1
  and warnings[#warnings]:find("effect_output.j604-mic", 1, true)
  and warnings[#warnings]:find("iterate_params failed", 1, true),
  "iterate_params failure must log a warning with dsp.name and error")
dsp_v._state.fail_read = false

dsp_v._state.fail_write = true
fire("node/omarchy-asahi-mic-props", simple_ev(dsp_v))
assert(#dsp_v._state.writes == 3, "set_param error must be caught cleanly")
assert(#warnings == warns_before_err + 2
  and warnings[#warnings]:find("effect_output.j604-mic", 1, true)
  and warnings[#warnings]:find("set_param failed", 1, true),
  "set_param failure must log a warning with dsp.name and error")
dsp_v._state.fail_write = false

-- A Props change after link loss must wait until the capture link returns.
local capture_link = links[1]
links = {}
fire("node/omarchy-asahi-mic-links", simple_ev(capture_link, { ["event.type"] = "link-removed", ["link.output.node"] = "901" }))
fire("node/omarchy-asahi-mic-props", simple_ev(dsp_v))
assert(#dsp_v._state.writes == 3, "unlinked DSP must remain untouched")
links = { capture_link }
fire("node/omarchy-asahi-mic-links", simple_ev(capture_link, { ["event.type"] = "link-added" }))
assert(#dsp_v._state.writes == 4 and dsp_v._state.writes[4][1] == 1.0, "relinking the hidden DSP must restore unity")
fire("node/omarchy-asahi-mic-node-removed", simple_ev({ id = 901 }))
assert(metadata["0:omarchy.asahi-mic.dsp"] == nil)

print("ok - WirePlumber Lua policy passes permission ordering, sandbox bounds, stale proxy, AUX0 retry, capture-loss recovery, and DSP unity normalization")
LUA
