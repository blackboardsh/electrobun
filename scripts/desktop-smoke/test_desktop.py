"""Regression checks for desktop process ownership without touching the desktop."""
import os
import ctypes
import json
from collections import namedtuple
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import Mock, patch
from types import SimpleNamespace

import desktop
from desktop import stop, counter_difference, ocr_regions, ocr_token, rendered_surface, app_failure


class HostViewportPreparationTests(unittest.TestCase):
    def fixture(self, *, height=680, host_y=460, child_y=770, capture_cost=0, ocr_error=None):
        clock, offset = [0.0], [0]
        captures, reads, scrolls, observation = [], [], [], {}
        def scroll(notches):
            scrolls.append(notches)
            offset[0] += notches * 40
        def capture(sample):
            clock[0] += capture_cost
            frame = {'number': len(captures), 'host': 0 < host_y + offset[0] < height,
                     'child': 0 < child_y + offset[0] < height}
            captures.append(frame)
            return frame
        def recognize(frame, **kwargs):
            reads.append(frame)
            clock[0] += 0.1
            if ocr_error:
                raise ocr_error
            return ('Mask & Passthrough Controls' if frame['host'] else '') + '\n' + (
                'Search Target A' if frame['child'] else '')
        def prepare():
            return desktop.prepare_host_view('Mask & Passthrough Controls', 'Search Target A',
                capture, recognize, scroll, notches=-1, observation=observation,
                clock=lambda: clock[0], sleep=lambda seconds: clock.__setitem__(0, clock[0] + seconds),
                regions=lambda frame: [(frame, 0, '--psm 11', 1, 0)])
        return SimpleNamespace(prepare=prepare, clock=clock, captures=captures, reads=reads,
                               scrolls=scrolls, observation=observation)

    def test_short_viewport_scrolls_real_host_until_both_anchors_share_one_frame(self):
        fixture = self.fixture()
        frame = fixture.prepare()
        self.assertFalse(fixture.captures[0]['child'], 'The previous single-scroll fixture cannot see the target')
        self.assertEqual(fixture.scrolls, [-1, -1, -1])
        self.assertTrue(frame['host'] and frame['child'])
        self.assertEqual(fixture.observation['outcome'], 'passed')
        for index in range(0, len(fixture.reads), 2):
            self.assertIs(fixture.reads[index], fixture.reads[index + 1])

    def test_tall_viewport_preserves_original_single_initial_scroll(self):
        fixture = self.fixture(height=1000)
        fixture.prepare()
        self.assertEqual(fixture.scrolls, [-1])

    def test_impossible_joint_visibility_never_combines_anchors_from_different_frames(self):
        fixture = self.fixture(host_y=90)
        with self.assertRaisesRegex(AssertionError, 'Host control anchor.*left the visible viewport'):
            fixture.prepare()
        self.assertTrue(fixture.captures[0]['host'])
        self.assertTrue(fixture.captures[-1]['child'])
        self.assertFalse(any(frame['host'] and frame['child'] for frame in fixture.captures))
        self.assertEqual(fixture.observation['outcome'], 'failed')

    def test_missing_child_fails_at_scroll_limit(self):
        fixture = self.fixture(child_y=10000)
        with self.assertRaisesRegex(desktop.TextObservationTimeout, 'jointly visible.*8 host scrolls'):
            fixture.prepare()
        self.assertEqual(len(fixture.scrolls), 8)
        self.assertLess(fixture.clock[0], 45)

    def test_capture_exhausting_existing_deadline_cannot_trigger_ocr_or_more_input(self):
        fixture = self.fixture(height=1000, capture_cost=44)
        with self.assertRaises(desktop.TextObservationTimeout):
            fixture.prepare()
        self.assertEqual(fixture.clock[0], 45)
        self.assertEqual(fixture.scrolls, [-1])
        self.assertEqual(fixture.reads, [])

    def test_ocr_failure_propagates_without_another_scroll(self):
        original = OSError('OCR unavailable')
        fixture = self.fixture(ocr_error=original)
        with self.assertRaises(OSError) as raised:
            fixture.prepare()
        self.assertIs(raised.exception, original)
        self.assertEqual(fixture.scrolls, [-1])


class TextObservationTests(unittest.TestCase):
    def inspect_image(self, outputs, *, deadline=5, costs=None, regions=None):
        clock = [0.0]
        calls = []
        observation = {}
        outputs = iter(outputs)
        costs = iter(costs or [])

        def recognize(image, *, config, timeout):
            calls.append((image, config, timeout))
            clock[0] += next(costs, 0)
            value = next(outputs)
            if isinstance(value, Exception):
                raise value
            return value

        def default_regions(image):
            for index in range(3):
                yield index, 0, f'pass-{index}', 1, 0

        def inspect():
            return desktop.image_has_text('frame', 'Rendered in a Portal', recognize,
                deadline=deadline, clock=lambda: clock[0], regions=regions or default_regions,
                observation=observation)

        return SimpleNamespace(inspect=inspect, clock=clock, calls=calls, observation=observation)

    def test_present_text_short_circuits_remaining_ocr_passes(self):
        run = self.inspect_image(['Rendered  IN\na Portal'], costs=[0.25])
        self.assertTrue(run.inspect())
        self.assertEqual(run.calls, [(0, 'pass-0', 5)])
        self.assertTrue(run.observation['present'])
        self.assertFalse(run.observation['ocrComplete'])
        self.assertEqual(run.observation['ocrElapsedSeconds'], 0.25)

    def test_absence_requires_every_region_and_decreasing_subprocess_budgets(self):
        run = self.inspect_image(['Open dialog', 'Cancel', ''], costs=[0.5, 1, 0.25])
        self.assertFalse(run.inspect())
        self.assertEqual([call[2] for call in run.calls], [5, 4.5, 3.5])
        self.assertTrue(run.observation['ocrComplete'])
        self.assertFalse(run.observation['present'])
        self.assertEqual(run.observation['ocrPasses'], 3)

    def test_later_region_can_find_text_without_false_absence(self):
        run = self.inspect_image(['', 'Rendered in a Portal'])
        self.assertTrue(run.inspect())
        self.assertEqual(len(run.calls), 2)

    def test_slow_matching_or_empty_ocr_cannot_succeed_after_analysis_deadline(self):
        for value in ('Rendered in a Portal', ''):
            with self.subTest(value=value):
                run = self.inspect_image([value], deadline=1, costs=[1])
                with self.assertRaises(desktop.TextObservationTimeout):
                    run.inspect()
                self.assertIsNone(run.observation['present'])
                self.assertFalse(run.observation['ocrComplete'])

    def test_ocr_timeout_or_read_error_never_becomes_absence(self):
        for error in (RuntimeError('Tesseract process timeout'), OSError('OCR unavailable')):
            with self.subTest(error=error):
                run = self.inspect_image(['', error])
                expected_type = desktop.TextFrameTimeout if isinstance(error, RuntimeError) else type(error)
                with self.assertRaises(expected_type) as raised:
                    run.inspect()
                self.assertEqual(str(raised.exception), str(error))
                self.assertEqual(len(run.calls), 2)
                self.assertIsNone(run.observation['present'])
                self.assertFalse(run.observation['ocrComplete'])
                self.assertEqual(run.observation['ocrError'], str(error))

    def test_expired_budget_never_starts_unbounded_zero_timeout_ocr(self):
        run = self.inspect_image([], deadline=0)
        with self.assertRaises(desktop.TextObservationTimeout):
            run.inspect()
        self.assertEqual(run.calls, [])

    def test_region_generation_time_counts_toward_analysis_deadline(self):
        def slow_regions(image):
            yield 0, 0, 'first', 1, 0
            run.clock[0] = 5

        run = self.inspect_image([''], regions=slow_regions)
        with self.assertRaises(desktop.TextObservationTimeout):
            run.inspect()
        self.assertEqual(len(run.calls), 1)
        self.assertIsNone(run.observation['present'])

    def test_empty_region_set_cannot_establish_absence(self):
        run = self.inspect_image([], regions=lambda image: iter(()))
        with self.assertRaisesRegex(RuntimeError, 'no regions'):
            run.inspect()
        self.assertIsNone(run.observation['present'])


class DeferredTextAnalysis:
    """A deterministic OCR completion; the injected clock advances in the caller."""
    def __init__(self, clock, completed, result):
        self.clock, self.completed, self.value = clock, completed, result
        self.closed = False

    def done(self):
        return self.clock() >= self.completed

    def result(self):
        assert self.done()
        return (*self.value, self.completed)

    def close(self, timeout):
        self.closed = True
        return True


class TextAnalysisThreadTests(unittest.TestCase):
    def test_ocr_runs_off_caller_and_cancellation_prevents_another_pass_and_joins(self):
        owner = threading.get_ident()
        entered, release = threading.Event(), threading.Event()
        calls = []

        def recognize(image, *, config, timeout):
            calls.append(threading.get_ident())
            entered.set()
            if not release.wait(2):
                raise RuntimeError('Test did not release OCR worker')
            return ''

        worker = desktop.TextAnalysis('immutable-frame', 'Portal', recognize,
            deadline=time.monotonic() + 5, clock=time.monotonic,
            regions=lambda image: [(image, 0, '--psm 11', 1, 0)] * 3)
        try:
            self.assertTrue(entered.wait(2))
            self.assertFalse(worker.done())
            self.assertNotEqual(calls[0], owner)
            worker.cancelled.set()
            release.set()
            found, evidence, error, _ = worker.future.result(timeout=2)
            self.assertIsNone(found)
            self.assertIsInstance(error, RuntimeError)
            self.assertIn('cancelled', str(error))
            self.assertEqual(evidence['ocrPasses'], 1)
            self.assertEqual(len(calls), 1)
            self.assertIsNone(evidence['present'])
            self.assertTrue(worker.close(2))
            self.assertFalse(worker.thread.is_alive())
        finally:
            release.set()
            worker.close(2)


class TextSubprocessTests(unittest.TestCase):
    def test_image_preparation_cannot_start_ocr_with_an_expired_budget(self):
        with patch.object(desktop.time, 'monotonic', side_effect=[0, 2]), \
                patch.object(desktop.subprocess, 'run') as run:
            with self.assertRaises(desktop.TextFrameTimeout):
                desktop.recognize_text(Mock(), config='--psm 11', timeout=1, command='tesseract')
        run.assert_not_called()

    def test_ocr_thread_limit_is_scoped_to_child_and_timeout_reaps_it(self):
        image = Mock()
        original = os.environ.get('OMP_THREAD_LIMIT')
        with patch.object(desktop.subprocess, 'run', side_effect=subprocess.TimeoutExpired('ocr', 2)) as run:
            with self.assertRaises(desktop.TextFrameTimeout):
                desktop.recognize_text(image, config='--psm 11', timeout=2, command='tesseract')
        argv, options = run.call_args.args[0], run.call_args.kwargs
        self.assertEqual(argv[0], 'tesseract')
        self.assertEqual(argv[2:], ['stdout', '--psm', '11'])
        self.assertEqual(options['env']['OMP_THREAD_LIMIT'], '1')
        self.assertEqual(os.environ.get('OMP_THREAD_LIMIT'), original)
        self.assertGreater(options['timeout'], 0)
        self.assertLessEqual(options['timeout'], 2)
        self.assertFalse(Path(argv[1]).parent.exists(), 'temporary image must be cleaned on timeout')

    def test_ocr_process_errors_remain_fatal_and_success_returns_text(self):
        with patch.object(desktop.subprocess, 'run', return_value=SimpleNamespace(
                returncode=0, stdout='Rendered in a Portal', stderr='')):
            self.assertEqual(desktop.recognize_text(Mock(), config='--psm 11', timeout=2,
                command='tesseract'), 'Rendered in a Portal')
        with patch.object(desktop.subprocess, 'run', return_value=SimpleNamespace(
                returncode=1, stdout='', stderr='Missing language data')):
            with self.assertRaisesRegex(RuntimeError, 'Missing language data'):
                desktop.recognize_text(Mock(), config='--psm 11', timeout=2, command='tesseract')


class TextBatchTests(unittest.TestCase):
    def test_batch_preserves_order_and_empty_middle_and_last_pages(self):
        images = [Mock() for _ in range(4)]
        saved_paths = []

        def process(argv, **options):
            saved_paths.extend(Path(argv[1]).read_text().splitlines())
            self.assertEqual(options['env']['OMP_THREAD_LIMIT'], '1')
            return SimpleNamespace(returncode=0, stdout='first\n\f\fthird\n\f', stderr='')

        with patch.object(desktop.subprocess, 'run', side_effect=process) as run:
            result = desktop.recognize_text_batch(images, config='--psm 6', timeout=2, command='tesseract')
        self.assertEqual(result, ['first\n', '', 'third\n', ''])
        self.assertEqual(run.call_count, 1)
        self.assertEqual([Path(path).name for path in saved_paths], [f'frame-{i}.png' for i in range(4)])
        for image, path in zip(images, saved_paths):
            image.save.assert_called_once_with(Path(path))
        self.assertFalse(Path(saved_paths[0]).parent.exists())

    def test_missing_or_extra_output_pages_cannot_prove_absence(self):
        for output in ['', 'one\ftwo\fextra']:
            with self.subTest(output=output):
                with patch.object(desktop, '_recognize_text_images', return_value=output):
                    with self.assertRaisesRegex(RuntimeError, 'pages for 2 images'):
                        desktop.recognize_text_batch([Mock(), Mock()], config='--psm 6', timeout=2, command='tesseract')

    def test_expired_batch_preparation_stops_saving_and_never_launches_ocr(self):
        clock = [0]
        images = [Mock() for _ in range(4)]
        images[0].save.side_effect = lambda path: clock.__setitem__(0, 2)
        with patch.object(desktop.time, 'monotonic', side_effect=lambda: clock[0]), \
                patch.object(desktop.subprocess, 'run') as run:
            with self.assertRaises(desktop.TextFrameTimeout):
                desktop.recognize_text_batch(images, config='--psm 6', timeout=1, command='tesseract')
        images[0].save.assert_called_once()
        for image in images[1:]:
            image.save.assert_not_called()
        run.assert_not_called()

    def test_batch_errors_and_timeouts_never_become_negative_evidence(self):
        regions = lambda frame: [('first', 0, 'sparse', 1, 0),
                                 ('second', 0, 'band', 1, 0), ('third', 0, 'band', 1, 0)]
        for failure in [desktop.TextFrameTimeout('batch timed out'), RuntimeError('missing page')]:
            evidence = {}
            with self.subTest(failure=failure), self.assertRaises(type(failure)):
                desktop.image_has_text('frame', 'Portal', lambda *args, **kwargs: '',
                    deadline=time.monotonic() + 5, regions=regions, observation=evidence,
                    recognize_batch=Mock(side_effect=failure))
            self.assertIsNone(evidence['present'])
            self.assertFalse(evidence['ocrComplete'])

    def test_consecutive_configs_preserve_every_region_and_complete_negative_scan(self):
        calls = []
        regions = [('one', 0, 'sparse', 1, 0), ('two', 0, 'band', 1, 0),
                   ('three', 120, 'band', 1, 0), ('four', 0, 'button', 1, 0), ('five', 0, 'band', 1, 0)]
        def single(image, **options):
            calls.append((options['config'], [image]))
            return image
        def batch(images, **options):
            calls.append((options['config'], images))
            return images
        evidence = {}
        self.assertFalse(desktop.image_has_text('frame', 'Portal', single, recognize_batch=batch,
            deadline=time.monotonic() + 5, regions=lambda frame: regions, observation=evidence))
        self.assertEqual(calls, [('sparse', ['one']), ('band', ['two', 'three']),
                                 ('button', ['four']), ('band', ['five'])])
        self.assertEqual(evidence['ocrText'], 'one\ntwo\nthree\nfour\nfive')
        self.assertEqual(evidence['ocrPasses'], 5)
        self.assertTrue(evidence['ocrComplete'])

    def test_cross_region_match_keeps_original_joined_text_semantics(self):
        regions = lambda frame: [('Rendered', 0, 'sparse', 1, 0),
                                 ('in a', 0, 'band', 1, 0), ('Portal', 120, 'band', 1, 0)]
        self.assertTrue(desktop.image_has_text('frame', 'Rendered in a Portal', lambda image, **kwargs: image,
            recognize_batch=lambda images, **kwargs: images, deadline=time.monotonic() + 5, regions=regions))

    def test_batch_uses_remaining_deadline_and_late_negative_output_is_unknown(self):
        clock, evidence, budgets = [0], {}, []
        def single(image, **options):
            clock[0] += 2
            return ''
        def batch(images, **options):
            budgets.append(options['timeout'])
            clock[0] += 3
            return ['', '']
        with self.assertRaises(desktop.TextFrameTimeout):
            desktop.image_has_text('frame', 'Portal', single, recognize_batch=batch,
                deadline=5, clock=lambda: clock[0], observation=evidence,
                regions=lambda frame: [('first', 0, 'sparse', 1, 0),
                    ('second', 0, 'band', 1, 0), ('third', 0, 'band', 1, 0)])
        self.assertEqual(budgets, [3])
        self.assertIsNone(evidence['present'])
        self.assertFalse(evidence['ocrComplete'])

    def test_first_positive_pass_never_generates_or_ocr_scans_later_regions(self):
        def regions(frame):
            yield 'Portal', 0, 'sparse', 1, 0
            self.fail('Positive sparse-text result must short-circuit region generation')
        batch = Mock()
        self.assertTrue(desktop.image_has_text('frame', 'Portal', lambda image, **kwargs: image,
            recognize_batch=batch, deadline=time.monotonic() + 5, regions=regions))
        batch.assert_not_called()


class TextResponseTests(unittest.TestCase):
    def observe(self, frames, *, present=False, capture_costs=(), ocr_costs=(),
                response=15, analysis=120, interval=0.5, error=None, crash_after_ocr=False,
                cleanup_error=None, frame_analysis=120, complete=True, respect_timeouts=True):
        clock, captures, reads, sleeps, observation = [0.0], [], [], [], {}
        frame_values = iter(frames)
        jobs = []
        capture_costs, ocr_costs = iter(capture_costs), iter(ocr_costs)

        def capture(sample):
            frame = next(frame_values, frames[-1])
            captures.append(frame)
            sample['screenshot'] = f'{len(captures)}-frame.png'
            clock[0] += next(capture_costs, 0)
            if isinstance(frame, Exception):
                raise frame
            return frame

        def recognize(frame, *, config, timeout):
            return frame

        def start_analysis(frame, expected, recognize, *, deadline, clock, regions, recognize_batch=None):
            self.assertTrue(not jobs or jobs[-1].done(), 'only one OCR analysis may run at a time')
            reads.append((frame, deadline - clock()))
            found = expected in frame
            cost = next(ocr_costs, 0)
            failure = error
            if respect_timeouts and cost > deadline - clock():
                cost = deadline - clock()
                failure = desktop.TextFrameTimeout('Tesseract process exceeded its frame budget')
            evidence = {'ocrPasses': 1, 'present': None if error else found,
                        'ocrComplete': complete and not error and not found}
            job = DeferredTextAnalysis(clock, clock() + cost, (found, evidence, failure))
            if cleanup_error:
                job.close = Mock(side_effect=cleanup_error)
            jobs.append(job)
            return job

        def health():
            if crash_after_ocr and reads:
                raise RuntimeError('App worker crashed')

        def sleep(seconds):
            sleeps.append(seconds)
            clock[0] += seconds

        def run():
            return desktop.observe_text('Portal', capture, recognize, present=present,
                response_timeout=response, analysis_timeout=analysis, interval=interval,
                frame_analysis_timeout=frame_analysis,
                observation=observation, clock=lambda: clock[0], sleep=sleep,
                require_running=health, regions=lambda frame: [(frame, 0, '--psm 11', 1, 0)],
                start_analysis=start_analysis)

        return SimpleNamespace(run=run, captures=captures, reads=reads, sleeps=sleeps,
                               clock=clock, observation=observation, jobs=jobs)

    def test_timely_closed_frame_can_finish_analysis_after_response_deadline(self):
        run = self.observe(['closed'], capture_costs=[1], ocr_costs=[76])
        self.assertEqual(run.run(), 'closed')
        self.assertEqual(run.observation['responseObservedSeconds'], 14.5)
        self.assertEqual(run.observation['elapsedSeconds'], 91)
        self.assertEqual(run.observation['samples'][-1]['analysisFinishedSeconds'], 91)
        self.assertEqual(run.reads, [('closed', 105)])

    def test_presence_has_same_separate_capture_and_analysis_semantics(self):
        run = self.observe(['Portal'], present=True, response=45, capture_costs=[44], ocr_costs=[10])
        self.assertEqual(run.run(), 'Portal')
        self.assertEqual(run.observation['responseObservedSeconds'], 44)
        self.assertEqual(run.observation['elapsedSeconds'], 54)

    def test_absence_captures_fresh_frames_then_analyzes_only_the_final_one(self):
        run = self.observe(['Portal', 'closed'], ocr_costs=[76])
        self.assertEqual(run.run(), 'closed')
        self.assertEqual(run.captures[0], 'Portal')
        self.assertTrue(all(frame == 'closed' for frame in run.captures[1:]))
        self.assertEqual(run.reads, [('closed', 105)])
        self.assertEqual(run.observation['responseObservedSeconds'], 14.5)
        self.assertEqual(run.observation['elapsedSeconds'], 91)
        self.assertEqual(run.observation['initialScreenshot'], '1-frame.png')
        self.assertEqual(run.observation['lastScreenshot'], '30-frame.png')

    def test_late_capture_is_rejected_before_ocr_even_when_it_shows_closed_dialog(self):
        run = self.observe(['closed'], capture_costs=[15.01])
        with self.assertRaisesRegex(desktop.TextObservationTimeout, 'capture deadline'):
            run.run()
        self.assertEqual(run.reads, [])
        self.assertFalse(run.observation['samples'][0]['eligible'])
        self.assertEqual(run.observation['outcome'], 'failed')

    def test_capture_completed_exactly_at_response_deadline_is_eligible(self):
        run = self.observe(['closed'], capture_costs=[15])
        self.assertEqual(run.run(), 'closed')
        self.assertEqual(run.observation['responseObservedSeconds'], 15)

    def test_analysis_overrun_cannot_pass_a_timely_closed_frame(self):
        run = self.observe(['closed'], ocr_costs=[120])
        with self.assertRaisesRegex(desktop.TextObservationTimeout, 'analysis deadline'):
            run.run()
        self.assertTrue(run.observation['samples'][0]['eligible'])
        self.assertEqual(run.observation['outcome'], 'failed')
        self.assertNotIn('matchedSample', run.observation)

    def test_slow_first_nonmatch_does_not_block_timely_presence_captures(self):
        run = self.observe(['not yet open', 'Portal'], present=True, response=45, ocr_costs=[76, 5])
        self.assertEqual(run.run(), 'Portal')
        self.assertEqual(run.observation['responseObservedSeconds'], 44.5)
        self.assertEqual(run.observation['elapsedSeconds'], 81)
        self.assertEqual(run.reads, [('not yet open', 120), ('Portal', 44)])
        self.assertEqual(len(run.captures), 90)
        self.assertTrue(all(sample['captureFinishedSeconds'] < 45 for sample in run.observation['samples']))

    def test_arm_capture_and_ocr_costs_still_preserve_a_timely_later_frame(self):
        run = self.observe(['not yet open', 'Portal'], present=True, response=45,
                           capture_costs=[5.532] * 20, ocr_costs=[60.859, 5])
        self.assertEqual(run.run(), 'Portal')
        self.assertLessEqual(run.observation['responseObservedSeconds'], 45)
        self.assertGreater(run.observation['samples'][0]['analysisFinishedSeconds'], 66)
        self.assertEqual(len(run.reads), 2)
        self.assertFalse(run.observation['samples'][-1]['eligible'])
        self.assertLess(run.observation['elapsedSeconds'], 120)

    def test_hung_early_frames_cannot_hide_a_later_timely_portal_frame(self):
        # The ARM runner showed the portal at27s, while OCR of the first
        # pre-dialog screenshot used up the entire120s analysis window.
        run = self.observe(['not yet open'] * 55 + ['Portal'], present=True,
            response=45, frame_analysis=20, ocr_costs=[120, 120, 3])
        self.assertEqual(run.run(), 'Portal')
        self.assertEqual(run.observation['elapsedSeconds'], 43)
        self.assertLessEqual(run.observation['responseObservedSeconds'], 45)
        self.assertEqual(run.reads, [('not yet open', 20), ('not yet open', 20), ('Portal', 20)])
        first = run.observation['samples'][0]
        self.assertIsNone(first['present'])
        self.assertFalse(first['ocrComplete'])
        self.assertIn('frame', first['ocrError'])

    def test_final_timely_frame_keeps_remaining_budget_for_complete_absence_analysis(self):
        # The measured Windows scan needs 86s. Do not first spend 20s scanning
        # and discarding an earlier frame whose OCR cannot finish that quickly.
        run = self.observe(['Portal', 'closed'], frame_analysis=20, ocr_costs=[86])
        self.assertEqual(run.run(), 'closed')
        self.assertEqual(run.reads, [('closed', 105)])
        self.assertEqual(run.observation['elapsedSeconds'], 101)
        self.assertLess(run.observation['responseObservedSeconds'], 15)
        self.assertEqual(len(run.jobs), 1)
        self.assertEqual(run.observation['samples'][-1]['analysisStartedSeconds'], 15)

    def test_transient_early_absence_cannot_override_the_final_visible_dialog(self):
        run = self.observe(['closed', 'Portal'])
        with self.assertRaises(desktop.TextObservationTimeout):
            run.run()
        self.assertEqual(run.reads, [('Portal', 105)])
        self.assertNotIn('matchedSample', run.observation)

    def test_final_scan_uses_previous_eligible_frame_when_last_capture_finishes_late(self):
        for final_eligible, late in [('closed', 'Portal'), ('Portal', 'closed')]:
            with self.subTest(final_eligible=final_eligible):
                run = self.observe([final_eligible, late], capture_costs=[14, 2])
                if final_eligible == 'closed':
                    self.assertEqual(run.run(), 'closed')
                    self.assertEqual(run.observation['responseObservedSeconds'], 14)
                else:
                    with self.assertRaises(desktop.TextObservationTimeout):
                        run.run()
                    self.assertNotIn('matchedSample', run.observation)
                self.assertFalse(run.observation['samples'][-1]['eligible'])
                self.assertEqual(run.reads, [(final_eligible, 103.5)])

    def test_timeout_and_incomplete_ocr_can_never_prove_absence(self):
        for options in ({'ocr_costs': [120] * 10}, {'complete': False}):
            with self.subTest(options=options):
                run = self.observe(['closed'], frame_analysis=20, **options)
                with self.assertRaises(desktop.TextObservationTimeout):
                    run.run()
                self.assertNotIn('matchedSample', run.observation)
                self.assertEqual(run.observation['outcome'], 'failed')
                self.assertEqual(len(run.jobs), 1)

    def test_only_eligible_frame_can_receive_one_final_retry_after_early_timeout(self):
        run = self.observe(['Portal'], present=True, frame_analysis=20, response=15,
            capture_costs=[14], interval=2, ocr_costs=[120, 40])
        self.assertEqual(run.run(), 'Portal')
        self.assertEqual(run.captures, ['Portal'])
        self.assertEqual(run.observation['responseObservedSeconds'], 14)
        self.assertEqual(run.reads, [('Portal', 20), ('Portal', 85)])
        self.assertEqual(run.observation['elapsedSeconds'], 75)
        self.assertEqual(len(run.observation['samples'][0]['analysisAttempts']), 2)
        self.assertNotIn('ocrError', run.observation['samples'][0])

    def test_late_capture_cannot_replace_or_invalidate_an_earlier_matching_frame(self):
        run = self.observe(['Portal', 'closed'], present=True, capture_costs=[0, 16], ocr_costs=[2])
        self.assertEqual(run.run(), 'Portal')
        self.assertEqual(run.observation['matchedSample'], 0)
        self.assertEqual(run.observation['responseObservedSeconds'], 0)
        self.assertFalse(run.observation['samples'][1]['eligible'])
        self.assertEqual(run.reads, [('Portal', 120)])

    def test_poll_wait_is_clamped_and_no_capture_starts_at_expired_deadline(self):
        run = self.observe(['closed'], present=True, response=1, ocr_costs=[0.8], interval=0.7)
        with self.assertRaises(desktop.TextObservationTimeout):
            run.run()
        self.assertEqual(run.captures, ['closed', 'closed'])
        self.assertEqual(len(run.sleeps), 2)
        self.assertAlmostEqual(run.sleeps[1], 0.3)
        self.assertEqual(run.clock[0], 1)

    def test_ocr_errors_and_capture_errors_preserve_failure_and_evidence(self):
        for capture_error in (False, True):
            with self.subTest(capture_error=capture_error):
                error = OSError('read failed')
                run = self.observe([error] if capture_error else ['closed'],
                                   error=None if capture_error else error)
                with self.assertRaises(OSError) as raised:
                    run.run()
                self.assertIs(raised.exception, error)
                self.assertEqual(run.observation['outcome'], 'failed')
                self.assertEqual(run.observation['lastScreenshot'], '1-frame.png' if capture_error else '30-frame.png')
                self.assertNotIn('matchedSample', run.observation)

    def test_app_crash_during_ocr_prevents_success(self):
        run = self.observe(['closed'], crash_after_ocr=True)
        with self.assertRaisesRegex(RuntimeError, 'App worker crashed'):
            run.run()
        self.assertEqual(run.observation['outcome'], 'failed')
        self.assertNotIn('matchedSample', run.observation)

    def test_unfinished_analysis_is_cancelled_and_cannot_revise_a_deadline_failure(self):
        run = self.observe(['closed'], ocr_costs=[121], respect_timeouts=False)
        with self.assertRaisesRegex(desktop.TextObservationTimeout, 'analysis deadline'):
            run.run()
        before = json.dumps(run.observation)
        self.assertTrue(run.jobs[0].closed)
        self.assertTrue(run.observation['ocrCleanupComplete'])
        run.clock[0] = run.jobs[0].completed + 1
        self.assertFalse(run.jobs[0].result()[0])
        self.assertEqual(json.dumps(run.observation), before)

    def test_capture_error_cancels_pending_ocr_and_keeps_original_failure(self):
        error = OSError('desktop capture failed')
        run = self.observe(['Portal', error], present=True, ocr_costs=[76])
        with self.assertRaises(OSError) as raised:
            run.run()
        self.assertIs(raised.exception, error)
        self.assertTrue(run.jobs[0].closed)
        self.assertEqual(run.observation['error'], str(error))

    def test_cleanup_error_does_not_replace_capture_failure(self):
        error = OSError('desktop capture failed')
        run = self.observe(['Portal', error], present=True, ocr_costs=[76], cleanup_error=RuntimeError('join failed'))
        with self.assertRaises(OSError) as raised:
            run.run()
        self.assertIs(raised.exception, error)
        self.assertEqual(run.observation['error'], str(error))
        self.assertEqual(run.observation['ocrCleanupError'], 'join failed')


class DesktopCaptureTests(unittest.TestCase):
    def setUp(self):
        from PIL import Image
        self.black = Image.new('RGBA', (150, 120), 'black')
        self.frame = self.black.copy()
        self.frame.putpixel((0, 0), (255, 255, 255, 255))
        self.now = 0
        self.errors = []
        self.prepare = Mock()
        self.retry = Mock(return_value=self.frame)

    def advance(self, seconds):
        self.now += seconds

    def capture(self, first, deadline=2):
        return desktop.mac_desktop_image(first, self.prepare, self.errors.append,
            deadline=deadline, retry=self.retry, clock=lambda: self.now, sleep=self.advance)

    def test_black_window_is_valid_and_copied_crop_preserves_rounded_origin(self):
        frame = self.capture(lambda: self.frame)
        crop = desktop.window_crop(frame, (1, 3, 25, 20), 100)
        self.assertEqual(crop.convert('RGB').getbbox(), None)
        self.assertEqual(desktop.desktop_point(crop.copy(), 1, 2), (2, 4))
        self.retry.assert_not_called()

    def test_transient_decode_and_black_display_recheck_bounds_within_budget(self):
        from PIL import UnidentifiedImageError
        self.prepare.side_effect = lambda: self.advance(0.125)
        self.retry.side_effect = [self.black, self.frame]
        result = self.capture(Mock(side_effect=UnidentifiedImageError('invalid PNG')))
        self.assertIs(result, self.frame)
        self.assertEqual(self.prepare.call_count, 2)
        self.assertEqual([call.args[0] for call in self.retry.call_args_list], [1.625, 1])
        self.assertEqual(len(self.errors), 2)
        self.assertIn('black', str(self.errors[-1]))

    def test_persistent_black_display_cannot_prove_absence(self):
        self.retry.return_value = self.black
        with self.assertRaisesRegex(OSError, 'black'):
            self.capture(lambda: self.black, deadline=45)
        self.assertEqual(len(self.errors), 3)
        self.retry.assert_called_with(5)

    def test_deadline_prevents_retry_and_excludes_late_success(self):
        with self.assertRaisesRegex(OSError, 'black'):
            self.capture(lambda: self.black, deadline=0.25)
        self.retry.assert_not_called()
        self.retry.side_effect = lambda timeout: self.advance(timeout + 1) or self.frame
        with self.assertRaisesRegex(TimeoutError, 'deadline'):
            self.capture(lambda: self.black)
        self.retry.assert_called_once_with(1.75)

    def test_failed_process_or_window_check_is_never_retried(self):
        self.prepare.side_effect = OSError('app exited')
        with self.assertRaisesRegex(OSError, 'app exited'):
            self.capture(lambda: self.black)
        self.prepare.assert_called_once()
        self.retry.assert_not_called()

    def test_native_retry_has_timeout_and_detaches_pixels_before_cleanup(self):
        def capture(args, *, check, timeout):
            self.assertTrue(check)
            self.assertEqual(timeout, 0.75)
            self.frame.save(args[-1])

        with patch.object(desktop.subprocess, 'run', side_effect=capture) as run:
            result = desktop.mac_retry_image(0.75)
        self.assertFalse(Path(run.call_args.args[0][-1]).exists())
        self.assertEqual(result.tobytes(), self.frame.tobytes())


class TextActionTests(unittest.TestCase):
    def exercise_action(self, *, present=False, never_changes=False, scale=1, transient=False):
        from contextlib import ExitStack
        from PIL import Image, ImageChops
        opened = Image.new('RGB', (160, 100), 'black')
        opened.paste('white', (0, 0, 80, 100))
        closed = ImageChops.invert(opened)
        initial, changed = (closed, opened) if present else (opened, closed)
        clock, clicked, input_time, post_click_captures, reads = [0.0], [False], [None], [0], []
        pre_click_captures = []
        size = namedtuple('Size', 'width height')(160 // scale, 100 // scale)
        label = 'Open' if present else 'Cancel'
        gui = SimpleNamespace(size=Mock(return_value=size), moveTo=Mock(), mouseDown=Mock(), mouseUp=Mock())
        ocr = SimpleNamespace(pytesseract=SimpleNamespace(tesseract_cmd='unused'),
            Output=SimpleNamespace(DICT='dict'), image_to_data=Mock(return_value={
                'text': [label], 'left': [60], 'top': [40], 'width': [40], 'height': [20]}))
        process = Mock()
        process.poll.return_value = None

        def release():
            clicked[0], input_time[0] = True, clock[0]

        def screenshot():
            self.assertEqual(threading.get_ident(), owner, 'only the caller may access the desktop')
            if not clicked[0]:
                pre_click_captures.append(clock[0])
                return initial
            post_click_captures[0] += 1
            if transient and post_click_captures[0] == 1:
                from PIL import UnidentifiedImageError
                raise UnidentifiedImageError('corrupt capture')
            if never_changes:
                # The later failure screenshot changes, while every eligible
                # assertion frame remains unchanged. It cannot rescue failure.
                return changed if clock[0] - input_time[0] >= 15 else initial
            return initial if post_click_captures[0] == 1 else changed

        def recognize(image, *, config, timeout):
            reads.append(timeout)
            return 'Rendered in a Portal' if image.getpixel((0, 0)) == (255, 255, 255) else 'Open dialog'

        owner = threading.get_ident()

        def start_analysis(image, expected, recognize, *, deadline, clock, regions, recognize_batch=None):
            self.assertEqual(threading.get_ident(), owner)
            value = recognize(image, config='--psm 11', timeout=deadline - clock())
            found = expected in value
            cost = 2 if len(reads) == 1 or never_changes else 16
            return DeferredTextAnalysis(clock, clock() + cost,
                (found, {'present': found, 'ocrPasses': 1, 'ocrComplete': not found}, None))

        def sleep(seconds):
            clock[0] += seconds

        gui.mouseUp.side_effect = release
        gui.screenshot = Mock(side_effect=screenshot)
        ocr.image_to_string = Mock(side_effect=recognize)
        with tempfile.TemporaryDirectory() as directory:
            plan = {'name': 'native-ui', 'title': 'Native UI kitchen sink', 'output': directory,
                    'cwd': directory, 'command': ['unused'], 'actions': [{'click': label,
                        'expectText' if present else 'absentText': 'Rendered in a Portal',
                        'expectChange': True, 'settle': 0}]}
            with ExitStack() as patches:
                patches.enter_context(patch.dict(sys.modules, {'pyautogui': gui, 'pytesseract': ocr}))
                patches.enter_context(patch.object(desktop.sys, 'platform', 'darwin' if transient else 'linux'))
                retry = patches.enter_context(patch.object(desktop, 'mac_retry_image', return_value=initial))
                patches.enter_context(patch.object(desktop.subprocess, 'Popen', return_value=process))
                patches.enter_context(patch.object(desktop, 'stop'))
                windows = patches.enter_context(patch.object(desktop, 'window', return_value=(0, 0, *size)))
                patches.enter_context(patch.object(desktop.time, 'monotonic', side_effect=lambda: clock[0]))
                patches.enter_context(patch.object(desktop.time, 'sleep', side_effect=sleep))
                patches.enter_context(patch.object(desktop, 'ocr_regions',
                    side_effect=lambda image: [(image, 0, '--psm 11', 1, 0)]))
                patches.enter_context(patch.object(desktop, 'TextAnalysis', side_effect=start_analysis))
                patches.enter_context(patch.object(desktop, 'recognize_text',
                    side_effect=lambda image, config, timeout, command: recognize(image, config=config, timeout=timeout)))
                if never_changes:
                    with self.assertRaisesRegex(desktop.TextObservationTimeout, 'capture deadline'):
                        desktop.inspect_app(plan)
                else:
                    desktop.inspect_app(plan)
            result = json.loads((Path(directory) / 'result.json').read_text())
            evidence = json.loads((Path(directory) / 'text-observations.jsonl').read_text())
            self.assertEqual(result['textObservations'], [evidence])
            if transient:
                retry.assert_called_once_with(5)
            else:
                retry.assert_not_called()
            self.assertEqual(len(pre_click_captures), 2)  # Render and target only.
            self.assertEqual(gui.mouseDown.call_count, 1)
            self.assertEqual(gui.mouseUp.call_count, 1)
            self.assertEqual(gui.moveTo.call_args_list, [unittest.mock.call(2, 2), unittest.mock.call(80 / scale, 50 / scale)])
            self.assertEqual(windows.call_args_list[0].kwargs, {})
            self.assertTrue(all(call.kwargs == {'activate': False} for call in windows.call_args_list[1:]))
            for sample in evidence['samples']:
                self.assertTrue((Path(directory) / sample['screenshot']).exists())
                self.assertTrue((Path(directory) / sample['windowScreenshot']).exists())
            if never_changes:
                with Image.open(Path(directory) / evidence['samples'][-1]['windowScreenshot']) as last:
                    self.assertIsNone(ImageChops.difference(last, initial).getbbox())
                with Image.open(Path(directory) / 'failure.png') as later:
                    self.assertIsNone(ImageChops.difference(later, changed).getbbox())
            return result, evidence

    def test_recovery_after_click_records_error_without_repeating_input(self):
        result, evidence = self.exercise_action(transient=True, present=True)
        self.assertTrue(result['ok'])
        self.assertEqual(result['diagnosticErrors'], [
            {'label': 'capture:presence-check', 'error': 'corrupt capture'}])
        self.assertGreaterEqual(evidence['samples'][0]['captureFinishedSeconds'], 0.25)

    def test_retina_target_uses_original_frame_without_a_scale_capture(self):
        self.exercise_action(scale=2)

    def test_presence_and_absence_observe_fresh_frames_after_exactly_one_original_click(self):
        for present in (False, True):
            with self.subTest(present=present):
                result, evidence = self.exercise_action(present=present)
                self.assertTrue(result['ok'])
                self.assertGreater(len(evidence['samples']), 2)
                self.assertAlmostEqual(evidence['responseObservedSeconds'], 2 if present else 14.5)
                self.assertEqual(evidence['elapsedSeconds'], 18 if present else 17)
                self.assertIn('visible-response-to-input', result['checks'])
                prefix = 'visible-text:' if present else 'occluded-text:'
                self.assertIn(prefix + 'Rendered in a Portal', result['checks'])

    def test_later_failure_screenshot_cannot_replace_original_deadline_evidence(self):
        result, evidence = self.exercise_action(never_changes=True)
        self.assertFalse(result['ok'])
        self.assertEqual(evidence['outcome'], 'failed')
        self.assertNotIn('occluded-text:Rendered in a Portal', result['checks'])
        self.assertNotIn('visible-response-to-input', result['checks'])
        self.assertTrue(all(sample['captureFinishedSeconds'] <= 15 for sample in evidence['samples']))
        self.assertNotEqual(evidence['lastScreenshot'], 'failure.png')


class WindowsDiagnosticTests(unittest.TestCase):
    def fake_user(self):
        # High bits catch accidental 32-bit HWND conversions even when these
        # tests run on macOS/Linux without loading user32.
        target, child, other = 0x1234567887654321, 0x1234567887654322, 0x1234567887654323
        def rect(hwnd, pointer):
            value = pointer._obj
            value.left, value.top, value.right, value.bottom = 10, 20, 210, 120
            return 1
        def owner(hwnd, pointer):
            pointer._obj.value = 77 if hwnd in (target, child) else 88
            return 99
        def layered(hwnd, color, alpha, flags):
            color._obj.value, alpha._obj.value, flags._obj.value = 0, 255, 2
            return 1
        user = SimpleNamespace(**{name: Mock(side_effect=effect) for name, effect in {
            'SetProcessDPIAware': lambda: 1,
            'FindWindowW': lambda cls, title: target,
            'IsWindow': lambda hwnd: bool(hwnd),
            'IsWindowVisible': lambda hwnd: bool(hwnd),
            'GetWindowRect': rect,
            'GetWindowThreadProcessId': owner,
            'GetForegroundWindow': lambda: target,
            'GetWindow': lambda hwnd, direction: other if hwnd == target else target,
            'WindowFromPoint': lambda point: child,
            'GetAncestor': lambda hwnd, flag: target,
            'GetWindowLongPtrW': lambda hwnd, index: 8 if index == -20 else -2147483648,
            'GetLayeredWindowAttributes': layered,
            'GetWindowDisplayAffinity': lambda hwnd, pointer: 0,
            'ShowWindow': lambda hwnd, command: 0,
            'SetWindowPos': lambda *args: 1,
            'SetForegroundWindow': lambda hwnd: 1,
        }.items()})
        return user, target, child, other

    def test_windows_observation_preserves_hwnd_width_and_child_hit_and_bounds_z_order(self):
        from ctypes import wintypes
        user, target, child, other = self.fake_user()
        with patch.object(ctypes, 'windll', SimpleNamespace(user32=user), create=True):
            state = desktop.windows_window_state(target)
        self.assertEqual(state['hwnd'], target)
        self.assertEqual(state['pid'], 77)
        self.assertEqual(state['style'], 0x80000000)
        self.assertTrue(state['topmost'])
        self.assertEqual(state['windowFromPointHwnd'], child)
        self.assertEqual(state['windowFromPointRootHwnd'], target)
        self.assertEqual(state['windowFromPoint']['pid'], 77)
        self.assertEqual(state['occlusionCandidates'][0]['hwnd'], other)
        self.assertEqual(state['zOrderWindowsExamined'], 1)
        self.assertFalse(state['zOrderTruncated'])
        self.assertEqual(state['layeredWindowAttributes']['alpha'], 255)
        self.assertEqual(state['displayAffinity'], {'return': 0, 'value': None})
        for name in ('GetForegroundWindow', 'GetWindow', 'WindowFromPoint', 'GetAncestor'):
            self.assertIs(getattr(user, name).restype, wintypes.HWND)
        self.assertEqual(user.WindowFromPoint.argtypes, [wintypes.POINT])
        self.assertIs(user.GetWindowLongPtrW.restype, ctypes.c_ssize_t)

    def test_activation_records_original_calls_once_and_never_adds_input(self):
        user, target, _, _ = self.fake_user()
        ordering = Mock()
        for name in ('ShowWindow', 'GetWindowRect', 'SetWindowPos', 'SetForegroundWindow'):
            ordering.attach_mock(getattr(user, name), name)
        diagnostics = Mock()
        with patch.object(desktop.sys, 'platform', 'win32'), patch.object(ctypes, 'windll', SimpleNamespace(user32=user), create=True):
            self.assertEqual(desktop.window('Bunny', diagnostics=diagnostics), (10, 20, 200, 100))
        self.assertEqual([call[0] for call in ordering.mock_calls],
                         ['ShowWindow', 'GetWindowRect', 'SetWindowPos', 'SetForegroundWindow'])
        label, handle, returns = diagnostics.record.call_args.args
        self.assertEqual((label, handle), ('activation', target))
        self.assertEqual(returns, {'SetProcessDPIAware': 1, 'ShowWindowPreviousVisibility': 0,
                                   'GetWindowRect': 1, 'SetWindowPos': 1, 'SetForegroundWindow': 1})

    def exercise_failure(self, enabled, platform='win32', broken_diagnostics=False):
        from PIL import Image
        frame = Image.new('RGB', (160, 100), 'black')
        frame.paste('white', (0, 0, 80, 100))
        size = namedtuple('Size', 'width height')(160, 100)
        gui = SimpleNamespace(position=Mock(return_value=(4, 5)), size=Mock(return_value=size),
                              moveTo=Mock(), screenshot=Mock(return_value=frame))
        ocr = SimpleNamespace(pytesseract=SimpleNamespace(tesseract_cmd='unused'))
        process = Mock()
        process.poll.return_value = None
        state = {'hwnd': 123, 'pid': 77, 'isWindow': True, 'visible': True, 'bounds': [0, 0, 160, 100]}
        active_finished = []
        def lookup(title, activate=True, diagnostics=None):
            if diagnostics is not None:
                diagnostics.record('activation' if activate else 'observation', 123)
            return 0, 0, 160, 100
        def observe(handle):
            if broken_diagnostics and active_finished:
                raise OSError('diagnostic read failed')
            return state.copy()
        def sleep(seconds):
            # Every added one-second wait must occur after the original
            # expectChange failure and its unchanged failure.png capture.
            if seconds == 1:
                self.assertTrue(active_finished)
        def screenshot():
            if gui.screenshot.call_count == 3:
                active_finished.append(True)
            if broken_diagnostics and gui.screenshot.call_count > 3:
                raise OSError('diagnostic screenshot failed')
            return frame if gui.screenshot.call_count <= 3 else Image.new('RGB', frame.size, 'red')
        gui.screenshot.side_effect = screenshot
        with tempfile.TemporaryDirectory() as directory:
            plan = {'name': 'bunny', 'title': 'Bunny', 'output': directory, 'cwd': directory,
                    'command': ['unused'], 'diagnostics': enabled,
                    'actions': [{'move': [0.5, 0.5], 'expectChange': True, 'settle': 0}]}
            with patch.dict(sys.modules, {'pyautogui': gui, 'pytesseract': ocr}), \
                    patch.dict(desktop.os.environ, {'SMOKE_TESSERACT': 'mock-tesseract'}), \
                    patch.object(desktop.sys, 'platform', platform), patch.object(desktop, 'window', side_effect=lookup), \
                    patch.object(desktop, 'windows_window_state', side_effect=observe) as observations, \
                    patch.object(desktop.subprocess, 'Popen', return_value=process), patch.object(desktop, 'stop'), \
                    patch.object(desktop.time, 'sleep', side_effect=sleep) as sleeps:
                with self.assertRaisesRegex(AssertionError, '^Input did not produce a visible change$'):
                    desktop.inspect_app(plan)
                self.assertEqual(ocr.pytesseract.tesseract_cmd, 'mock-tesseract')
            result = json.loads((Path(directory) / 'result.json').read_text())
            self.assertFalse(result['ok'])
            self.assertEqual(result['error'], 'Input did not produce a visible change')
            self.assertNotIn('visible-response-to-input', result['checks'])
            self.assertEqual(gui.moveTo.call_count, 2)
            self.assertIn('failure.png', result['screenshots'])
            return result, [call.args[0] for call in sleeps.call_args_list], observations.call_count

    def test_diagnostics_are_opt_in_and_add_no_delay_to_original_assertion(self):
        result, sleeps, observations = self.exercise_failure(False)
        self.assertEqual(sleeps, [2, 2, 0])
        self.assertEqual(observations, 0)
        self.assertNotIn('windowReadings', result)
        result, sleeps, observations = self.exercise_failure(True, platform='darwin')
        self.assertEqual(sleeps, [2, 2, 0])
        self.assertEqual(observations, 0)
        result, sleeps, observations = self.exercise_failure(True)
        self.assertEqual(sleeps, [2, 2, 0, 1, 1, 1])
        self.assertGreater(observations, 3)
        self.assertEqual([item['hwnd'] for item in result['windowReadings'] if item['label'].startswith('failure-later')], [123] * 3)
        self.assertTrue(result['pointerReadings'])

    def test_diagnostic_read_and_capture_errors_preserve_original_failure(self):
        result, sleeps, _ = self.exercise_failure(True, broken_diagnostics=True)
        self.assertEqual(sleeps, [2, 2, 0, 1, 1, 1])
        self.assertEqual(len(result['diagnosticErrors']), 6)

    def test_post_failure_never_follows_reused_hwnd_to_another_pid(self):
        from PIL import Image
        with tempfile.TemporaryDirectory() as directory:
            result = {'ok': False, 'error': 'original'}
            diagnostic = desktop.WindowsWindowDiagnostics(Path(directory), result)
            state = {'hwnd': 123, 'pid': 77, 'isWindow': True, 'visible': True, 'bounds': [0, 0, 2, 2]}
            with patch.object(desktop, 'windows_window_state', return_value=state):
                diagnostic.record('activation', 123)
            state = {**state, 'pid': 88}
            gui = Mock()
            gui.screenshot.return_value = Image.new('RGB', (2, 2))
            with patch.object(desktop, 'windows_window_state', return_value=state) as observations, patch.object(desktop.time, 'sleep'):
                diagnostic.after_failure(gui, [])
            self.assertEqual([call.args for call in observations.call_args_list], [(123,)] * 3)
            self.assertTrue(all(not row['sameOriginalWindow'] for row in result['windowReadings'][1:]))
            gui.size.assert_not_called()
            self.assertEqual(result['error'], 'original')
            self.assertFalse(result['ok'])


class WindowsCounterForegroundTests(unittest.TestCase):
    def exercise(self, *, owned=True, visible=True, foreign=True, activation_ok=True,
                 foreground_changes=True, changed_pid=False, foreground_ok=True,
                 post_raise_pid=False, post_raise_invalid=False, other_pid=88, check=None,
                 settle_states=None, settle_read_cost=0):
        target, other = 0x1234567887654321, 0x1234567887654322
        foreground = [other if foreign else target]
        raised = [False]
        events, sleeps, clock, sample_index = [], [], [0.0], [0]
        read_window_state = desktop.windows_counter_window_state

        def read_state(hwnd):
            state = read_window_state(hwnd)
            if raised[0]:
                if settle_states:
                    state.update(settle_states[min(sample_index[0], len(settle_states) - 1)])
                sample_index[0] += 1
                clock[0] += settle_read_cost
            return state

        def sleep(seconds):
            sleeps.append(seconds)
            clock[0] += seconds

        def owner(hwnd, pointer):
            pointer._obj.value = (88 if changed_pid or (raised[0] and post_raise_pid) else 77) if hwnd == target else other_pid
            return 99

        def title(hwnd, buffer, size):
            buffer.value = 'WSL update prompt' if hwnd == other else 'Electrobun UI'
            return len(buffer.value)

        def activate(hwnd):
            events.append(('foreground', hwnd))
            raised[0] = True
            if foreground_changes:
                foreground[0] = hwnd
            return activation_ok and foreground_ok

        user = SimpleNamespace(**{name: Mock(side_effect=effect) for name, effect in {
            'IsWindow': lambda hwnd: not (raised[0] and post_raise_invalid),
            'IsWindowVisible': lambda hwnd: visible,
            'GetWindowThreadProcessId': owner,
            'GetForegroundWindow': lambda: foreground[0],
            'GetWindowTextW': title,
            'SetWindowPos': lambda *args: events.append(('position', *args)) or activation_ok,
            'SetForegroundWindow': activate,
            'ShowWindow': lambda *args: self.fail('Foreground guard must never show/resize a window'),
        }.items()})
        ownership = {'verified': owned, 'windowPid': 77, 'rootPid': 11,
                     'ownedProcesses': [{'pid': 11}, {'pid': 77}]}
        error, result = None, {}
        with tempfile.TemporaryDirectory() as directory:
            guard = desktop.WindowsCounterForegroundGuard('Electrobun UI', 11, Path(directory), result)
            with patch.object(ctypes, 'windll', SimpleNamespace(user32=user), create=True), \
                    patch.object(desktop, 'windows_find_window', return_value=(target, 77)) as find, \
                    patch.object(desktop, 'windows_process_ancestry', return_value=ownership) as ancestry, \
                    patch.object(desktop, 'windows_counter_window_state', side_effect=read_state), \
                    patch.object(desktop.time, 'monotonic', side_effect=lambda: clock[0]), \
                    patch.object(desktop.time, 'sleep', side_effect=sleep):
                try:
                    (check or (lambda guard, foreground: guard.check('capture:counter')))(guard, foreground)
                except RuntimeError as caught:
                    error = caught
            evidence = [json.loads(line) for line in (Path(directory) / 'counter-foreground.jsonl').read_text().splitlines()]
        self.assertEqual(result['counterForegroundReadings'], evidence)
        return SimpleNamespace(user=user, target=target, other=other, error=error, evidence=evidence,
                               events=events, find=find, ancestry=ancestry, sleeps=sleeps, elapsed=clock[0])

    def test_foreign_prompt_raises_only_verified_visible_app_and_records_evidence(self):
        from ctypes import wintypes
        run = self.exercise()
        self.assertIsNone(run.error)
        run.ancestry.assert_called_once_with(77, 11)
        position, activation = run.events
        self.assertEqual(position[:2], ('position', run.target))
        self.assertEqual(position[2].value, wintypes.HWND(-1).value)
        self.assertEqual(position[3:], (0, 0, 0, 0, 0x0001 | 0x0002))
        self.assertEqual(activation, ('foreground', run.target))
        self.assertEqual(run.evidence[0]['foreignForeground'],
                         {'hwnd': run.other, 'pid': 88, 'title': 'WSL update prompt'})
        self.assertEqual(run.evidence[0]['activationReturns'], {'SetWindowPos': True, 'SetForegroundWindow': True})
        self.assertEqual(run.evidence[0]['outcome'], 'restored')
        self.assertIs(run.user.GetForegroundWindow.restype, wintypes.HWND)
        self.assertEqual(run.user.SetWindowPos.argtypes[:2], [wintypes.HWND, wintypes.HWND])
        run.user.ShowWindow.assert_not_called()

    def test_owned_foreground_is_left_unchanged(self):
        for options in ({'foreign': False}, {'other_pid': 11}):
            with self.subTest(options=options):
                run = self.exercise(**options)
                self.assertIsNone(run.error)
                self.assertEqual(run.events, [])
                self.assertEqual(run.evidence[0]['outcome'], 'already-owned')
                run.user.SetWindowPos.assert_not_called()
                run.user.SetForegroundWindow.assert_not_called()

    def test_unowned_hidden_or_reused_window_fails_before_activation(self):
        for options in ({'owned': False}, {'visible': False}, {'changed_pid': True}):
            with self.subTest(options=options):
                run = self.exercise(**options)
                self.assertIsInstance(run.error, RuntimeError)
                self.assertEqual(run.evidence[0]['outcome'], 'failed')
                self.assertEqual(run.events, [])

    def test_api_failure_or_unchanged_foreground_cannot_allow_input(self):
        for options in ({'activation_ok': False}, {'foreground_ok': False}, {'foreground_changes': False}):
            with self.subTest(options=options):
                run = self.exercise(**options)
                self.assertRegex(str(run.error), 'could not establish app foreground')
                self.assertEqual(run.evidence[0]['outcome'], 'failed')
                self.assertIn('activationReturns', run.evidence[0])
                self.assertIn('after', run.evidence[0])
                if options.get('foreground_ok') is False:
                    self.assertEqual(run.evidence[0]['activationReturns'],
                                     {'SetWindowPos': True, 'SetForegroundWindow': False})

    def test_post_raise_identity_change_cannot_establish_foreground(self):
        for options in ({'post_raise_pid': True}, {'post_raise_invalid': True}):
            with self.subTest(options=options):
                run = self.exercise(**options)
                self.assertRegex(str(run.error), 'could not establish app foreground')
                self.assertEqual(run.evidence[0]['outcome'], 'failed')
                self.assertEqual(run.evidence[0]['activationReturns'],
                                 {'SetWindowPos': True, 'SetForegroundWindow': True})

    def test_activation_waits_for_null_and_foreign_foreground_to_settle(self):
        run = self.exercise(settle_states=[
            {'foreground': {'hwnd': 0, 'pid': 0, 'title': ''}},
            {'foreground': {'hwnd': 123, 'pid': 88, 'title': 'WSL update prompt'}},
            {},
        ])
        self.assertIsNone(run.error)
        self.assertEqual(run.sleeps, [0.05, 0.05])
        self.assertEqual(run.evidence[0]['outcome'], 'restored')
        self.assertEqual([state['foreground']['hwnd'] for state in run.evidence[0]['settleSamples']],
                         [0, 123, run.target])
        self.assertEqual(run.evidence[0]['after']['foreground']['pid'], 77)
        run.user.SetForegroundWindow.assert_called_once_with(run.target)
        run.user.SetWindowPos.assert_called_once()

    def test_null_or_foreign_foreground_exhausts_bounded_observation(self):
        for state in ({'foreground': {'hwnd': 0, 'pid': 0, 'title': ''}},
                      {'foreground': {'hwnd': 123, 'pid': 88, 'title': 'WSL update prompt'}}):
            with self.subTest(state=state):
                run = self.exercise(settle_states=[state])
                self.assertRegex(str(run.error), 'could not establish app foreground')
                self.assertAlmostEqual(run.elapsed, 5.0)
                self.assertEqual(run.evidence[0]['settleTimeoutSeconds'], 5.0)
                self.assertLessEqual(len(run.evidence[0]['settleSamples']), 102)
                self.assertTrue(all(0 < delay <= 0.05 for delay in run.sleeps))
                run.user.SetForegroundWindow.assert_called_once_with(run.target)

    def test_settling_stops_immediately_if_identity_or_visibility_changes(self):
        pending = {'foreground': {'hwnd': 0, 'pid': 0, 'title': ''}}
        for changed in ({'pid': 88}, {'isWindow': False}, {'visible': False}):
            with self.subTest(changed=changed):
                run = self.exercise(settle_states=[pending, changed, {}])
                self.assertRegex(str(run.error), 'could not establish app foreground')
                self.assertEqual(run.sleeps, [0.05])
                self.assertEqual(len(run.evidence[0]['settleSamples']), 2)
                self.assertEqual(run.evidence[0]['outcome'], 'failed')

    def test_late_foreground_success_and_api_failure_cannot_pass(self):
        late = self.exercise(settle_read_cost=5.001)
        self.assertRegex(str(late.error), 'could not establish app foreground')
        self.assertEqual(late.sleeps, [])
        self.assertEqual(late.evidence[0]['after']['foreground']['hwnd'], late.target)
        for options in ({'activation_ok': False}, {'foreground_ok': False}):
            with self.subTest(options=options):
                run = self.exercise(**options)
                self.assertRegex(str(run.error), 'could not establish app foreground')
                self.assertEqual(run.sleeps, [])
                self.assertEqual(len(run.evidence[0]['settleSamples']), 1)

    def test_verified_identity_is_pinned_across_observations(self):
        def check(guard, foreground):
            guard.check('first')
            with patch.object(desktop, 'windows_find_window', return_value=(123, 88)):
                guard.check('second')
        run = self.exercise(foreign=False, check=check)
        self.assertRegex(str(run.error), 'identity changed')
        self.assertEqual([item['outcome'] for item in run.evidence], ['already-owned', 'failed'])
        self.assertEqual(run.events, [])

    def test_guard_is_scoped_to_windows_counter_actions(self):
        process = SimpleNamespace(pid=11)
        for platform, actions in (('win32', [{'expectBunnyRotation': True}]),
                                  ('win32', [{'absentText': 'Portal'}]),
                                  ('darwin', [{'expectCounter': 'reset'}]),
                                  ('linux', [{'expectCounter': 'incremented'}])):
            with self.subTest(platform=platform, actions=actions), \
                    patch.object(desktop.sys, 'platform', platform), \
                    patch.object(desktop, 'WindowsCounterForegroundGuard') as constructor:
                self.assertIsNone(desktop.counter_foreground_guard({'actions': actions}, process, Path('.'), {}))
                constructor.assert_not_called()
        with patch.object(desktop.sys, 'platform', 'win32'):
            self.assertIsInstance(desktop.counter_foreground_guard(
                {'title': 'Counter', 'actions': [{'expectCounter': 'reset'}]}, process, Path('.'), {}),
                desktop.WindowsCounterForegroundGuard)

    def exercise_counter_actions(self, *, fail_input=False):
        from contextlib import ExitStack
        from PIL import Image
        fixtures = Path(__file__).parent / 'fixtures'
        frames = []
        for name in ('counter-zero.png', 'counter-one.png'):
            frame = Image.new('RGB', (900, 700), 'black')
            with Image.open(fixtures / name) as counter:
                frame.paste(counter.convert('RGB'), (135, 200))
            frames.append(frame)
        clock, clicks, foreground, failed = [0.0], [0], [True], [False]
        events = []

        def guard(label):
            events.append(('guard', label))
            if fail_input and label == 'input:click':
                failed[0] = True
                raise RuntimeError('Counter foreground guard could not establish app foreground')
            foreground[0] = True

        def input_event(kind):
            self.assertTrue(foreground[0], 'Input must follow foreground verification, including after OCR')
            events.append((kind,))

        def release():
            input_event('up')
            clicks[0] += 1

        def screenshot():
            if not failed[0]:
                self.assertTrue(foreground[0])
                self.assertEqual(events[-1][0], 'guard', 'Every active screenshot needs a fresh foreground check')
                self.assertTrue(events[-1][1].startswith('capture:'))
            events.append(('screenshot',))
            return frames[clicks[0] % 2]

        def recognize(*args, **kwargs):
            events.append(('ocr',))
            # Model the foreign prompt appearing while OCR was working.
            foreground[0] = False
            return {'text': ['Increment', 'Reset'], 'left': [40, 90], 'top': [60, 60],
                    'width': [40, 40], 'height': [20, 20]}

        gui = SimpleNamespace(size=Mock(return_value=namedtuple('Size', 'width height')(900, 700)),
                              moveTo=Mock(side_effect=lambda *args, **kwargs: input_event('move')),
                              mouseDown=Mock(side_effect=lambda: input_event('down')),
                              mouseUp=Mock(side_effect=release), screenshot=Mock(side_effect=screenshot))
        ocr = SimpleNamespace(pytesseract=SimpleNamespace(tesseract_cmd='unused'),
                              Output=SimpleNamespace(DICT='dict'), image_to_data=Mock(side_effect=recognize))
        process = SimpleNamespace(pid=11, poll=lambda: None)
        checker = Mock()
        checker.check.side_effect = guard
        with tempfile.TemporaryDirectory() as directory:
            plan = {'name': 'ui-wgpu', 'title': 'Electrobun UI', 'cwd': directory, 'output': directory,
                    'command': ['unused'], 'actions': [
                        {'click': 'Increment', 'expectCounter': 'incremented', 'settle': 0},
                        {'click': 'Reset', 'expectCounter': 'reset', 'settle': 0}]}
            with ExitStack() as patches:
                patches.enter_context(patch.dict(sys.modules, {'pyautogui': gui, 'pytesseract': ocr}))
                patches.enter_context(patch.object(desktop.sys, 'platform', 'win32'))
                patches.enter_context(patch.object(desktop.subprocess, 'Popen', return_value=process))
                patches.enter_context(patch.object(desktop, 'stop'))
                constructor = patches.enter_context(patch.object(desktop, 'WindowsCounterForegroundGuard', return_value=checker))
                windows = patches.enter_context(patch.object(desktop, 'window', return_value=(0, 0, 900, 700)))
                patches.enter_context(patch.object(desktop.time, 'monotonic', side_effect=lambda: clock[0]))
                patches.enter_context(patch.object(desktop.time, 'sleep',
                    side_effect=lambda seconds: clock.__setitem__(0, clock[0] + seconds)))
                patches.enter_context(patch.object(desktop, 'ocr_regions',
                    side_effect=lambda image: [(image, 0, '--psm 11', 1, 0)]))
                if fail_input:
                    with self.assertRaisesRegex(RuntimeError, 'could not establish app foreground'):
                        desktop.inspect_app(plan)
                else:
                    desktop.inspect_app(plan)
            result = json.loads((Path(directory) / 'result.json').read_text())
        self.assertEqual(constructor.call_count, 1)
        self.assertEqual(constructor.call_args.args[:2], ('Electrobun UI', 11))
        self.assertTrue(all(call.kwargs['activate'] is False for call in windows.call_args_list))
        self.assertEqual(gui.mouseDown.call_count, 0 if fail_input else 2)
        self.assertEqual(gui.mouseUp.call_count, gui.mouseDown.call_count)
        return result, events

    def test_counter_flow_guards_after_ocr_and_preserves_real_increment_and_reset_checks(self):
        result, events = self.exercise_counter_actions()
        self.assertTrue(result['ok'])
        self.assertIn('visible-counter:incremented', result['checks'])
        self.assertIn('visible-counter:reset', result['checks'])
        self.assertEqual(sum(event == ('guard', 'input:click') for event in events), 2)

    def test_guard_failure_prevents_click_and_leaves_failure_capture_unmodified(self):
        result, events = self.exercise_counter_actions(fail_input=True)
        self.assertFalse(result['ok'])
        self.assertNotIn('visible-counter:incremented', result['checks'])
        self.assertEqual(events[-2:], [('guard', 'input:click'), ('screenshot',)])
        self.assertEqual(result['screenshots'][-1], 'failure.png')


class NativeOnlyDiagnosticTests(unittest.TestCase):
    def exercise_outcome(self, *, success=False, enabled=True, legacy=True,
                         platform='win32', ownership=True, reused=False, initial_reused=False,
                         broken=False, thread_errors=False):
        from contextlib import ExitStack
        from PIL import Image, ImageChops
        frame = Image.new('RGB', (160, 100), 'black')
        frame.paste('white', (0, 0, 80, 100))
        changed = ImageChops.invert(frame)
        size = namedtuple('Size', 'width height')(160, 100)
        gui = SimpleNamespace(position=Mock(return_value=(80, 50)), size=Mock(return_value=size),
                              moveTo=Mock(), screenshot=Mock())
        ocr = SimpleNamespace(pytesseract=SimpleNamespace(tesseract_cmd='unused'))
        process = Mock(pid=9)
        process.poll.return_value = None
        user, handle, _, _ = WindowsDiagnosticTests().fake_user()
        events = []
        fixed = []
        active_shots = 2 if success else 3
        original_error = 'Input did not produce a visible change'
        original_helper = desktop.native_only_after_outcome
        original_constructor = desktop.WindowsWindowDiagnostics
        original_find = desktop.windows_find_window

        def assert_fixed(operation):
            self.assertTrue(fixed, f'{operation} ran before the original outcome was fixed')
            outcome = fixed[0]
            self.assertEqual(outcome['ok'], success)
            self.assertEqual(outcome.get('error'), None if success else original_error)
            events.append(('native', operation))

        def construct(output, result):
            assert_fixed('constructor')
            self.assertIs(result, fixed[0])
            return original_constructor(output, result)

        def find(title):
            assert_fixed('FindWindowW')
            return original_find(title)

        def ancestry(window_pid, root_pid):
            assert_fixed('process ancestry')
            self.assertEqual((window_pid, root_pid), (77, process.pid))
            return {'verified': ownership, 'windowPid': window_pid, 'rootPid': root_pid,
                    'chain': [77, 55, 9] if ownership else [77, 55]}

        def observe(hwnd):
            assert_fixed('window state')
            self.assertEqual(hwnd, handle)
            if broken and observations.call_count > 1:
                raise OSError('post-outcome native read failed')
            return {'hwnd': hwnd, 'pid': 88 if initial_reused or reused and observations.call_count > 1 else 77,
                    'threadId': 99, 'isWindow': True, 'visible': True, 'bounds': [0, 0, 160, 100]}

        def thread_read(kind, *args):
            assert_fixed(kind)
            self.assertTrue(ownership)
            self.assertFalse(initial_reused)
            self.assertEqual(ancestries.call_count, 1)
            self.assertEqual(observations.call_count, 1, 'thread reads require the verified initial window state')
            self.assertEqual(args, (77, 99, handle) if kind == 'child threads' else (77, 99))
            if thread_errors:
                if kind == 'process threads':
                    raise subprocess.TimeoutExpired('powershell', 3)
                raise OSError(kind + ' read failed')
            return {'windowThreadId': 99, 'inspectedPid': 77}

        def pointer():
            assert_fixed('pointer position')
            return 80, 50

        def lookup(title, activate=True, diagnostics=None):
            self.assertFalse(fixed, 'post-outcome diagnostics must not re-find or reactivate through window()')
            self.assertIsNone(diagnostics, 'legacy native diagnostics must be suppressed during active assertions')
            events.append(('window', activate))
            return 0, 0, 160, 100

        def move(*args, **kwargs):
            self.assertFalse(fixed, 'diagnostics must not add mouse input after the outcome')
            events.append(('move', args, kwargs))

        def sleep(seconds):
            events.append(('sleep', seconds, bool(fixed)))
            if fixed:
                self.assertFalse(success, 'successful checks must not gain diagnostic waits')
                self.assertEqual(seconds, 1)

        def screenshot():
            count = gui.screenshot.call_count
            events.append(('screenshot', count, bool(fixed)))
            if count <= active_shots:
                self.assertFalse(fixed, 'all original screenshots must precede diagnostics')
                return changed if success and count == 2 else frame
            assert_fixed('later screenshot')
            if broken:
                raise OSError('post-outcome screenshot failed')
            # Later painting is intentionally dramatic. It cannot rescue the
            # original expectChange assertion or overwrite its failure.png.
            return Image.new('RGB', frame.size, 'red')

        def after_outcome(plan, output, result, child, actual_gui, shots):
            self.assertEqual(result['ok'], success)
            self.assertEqual(result.get('error'), None if success else original_error)
            self.assertEqual(gui.screenshot.call_count, active_shots)
            self.assertEqual(shots, ['01-rendered.png', '02-02-interaction.png'] + ([] if success else ['failure.png']))
            if not success:
                with Image.open(Path(output) / 'failure.png') as failure:
                    self.assertIsNone(ImageChops.difference(failure.convert('RGB'), frame).getbbox())
            self.assertIs(child, process)
            self.assertIs(actual_gui, gui)
            fixed.append(result)
            original_outcome = (result['ok'], result.get('error'), list(result['checks']))
            original_helper(plan, output, result, child, actual_gui, shots)
            self.assertEqual((result['ok'], result.get('error'), result['checks']), original_outcome)

        gui.position.side_effect = pointer
        gui.moveTo.side_effect = move
        gui.screenshot.side_effect = screenshot
        with tempfile.TemporaryDirectory() as directory:
            plan = {'name': 'bunny', 'title': 'Bunny', 'output': directory, 'cwd': directory,
                    'command': ['unused'], 'nativeOnlyDiagnostics': enabled, 'diagnostics': legacy,
                    'actions': [{'move': [0.5, 0.5], 'expectChange': True, 'settle': 0}]}
            with ExitStack() as patches:
                patches.enter_context(patch.dict(sys.modules, {'pyautogui': gui, 'pytesseract': ocr}))
                patches.enter_context(patch.object(desktop.sys, 'platform', platform))
                patches.enter_context(patch.object(ctypes, 'windll', SimpleNamespace(user32=user), create=True))
                patches.enter_context(patch.object(desktop.subprocess, 'Popen', return_value=process))
                patches.enter_context(patch.object(desktop, 'stop'))
                patches.enter_context(patch.object(desktop, 'window', side_effect=lookup))
                patches.enter_context(patch.object(desktop.time, 'sleep', side_effect=sleep))
                patches.enter_context(patch.object(desktop, 'native_only_after_outcome', side_effect=after_outcome))
                constructors = patches.enter_context(patch.object(desktop, 'WindowsWindowDiagnostics', side_effect=construct))
                finds = patches.enter_context(patch.object(desktop, 'windows_find_window', side_effect=find))
                ancestries = patches.enter_context(patch.object(desktop, 'windows_process_ancestry', side_effect=ancestry))
                observations = patches.enter_context(patch.object(desktop, 'windows_window_state', side_effect=observe))
                dispatcher_threads = patches.enter_context(patch.object(desktop, 'windows_dispatcher_threads',
                    side_effect=lambda *args: thread_read('dispatcher threads', *args)))
                child_threads = patches.enter_context(patch.object(desktop, 'windows_child_threads',
                    side_effect=lambda *args: thread_read('child threads', *args)))
                process_threads = patches.enter_context(patch.object(desktop, 'windows_thread_snapshot',
                    side_effect=lambda *args: thread_read('process threads', *args)))
                if success:
                    desktop.inspect_app(plan)
                else:
                    with self.assertRaisesRegex(AssertionError, '^Input did not produce a visible change$'):
                        desktop.inspect_app(plan)
            result = json.loads((Path(directory) / 'result.json').read_text())
            self.assertEqual(result['ok'], success)
            self.assertEqual(result.get('error'), None if success else original_error)
            for reader in (dispatcher_threads, child_threads, process_threads):
                self.assertEqual(reader.call_count,
                    int(enabled and platform == 'win32' and ownership and not initial_reused))
            self.assertNotIn('visibleChangeMeans', result, 'legacy metrics must also be suppressed by native-only mode')
            self.assertEqual([event for event in events if event[0] == 'window'],
                             [('window', True)] + [('window', False)] * 4)
            self.assertEqual([event for event in events if event[0] == 'move'],
                             [('move', (2, 2), {}), ('move', (80.0, 50.0), {'duration': 0.3})])
            self.assertEqual([event[1] for event in events if event[0] == 'sleep' and not event[2]], [2, 2, 0])
            user.ShowWindow.assert_not_called()
            user.SetWindowPos.assert_not_called()
            user.SetForegroundWindow.assert_not_called()
            if not success:
                with Image.open(Path(directory) / 'failure.png') as failure:
                    self.assertIsNone(ImageChops.difference(failure.convert('RGB'), frame).getbbox())
            return SimpleNamespace(result=result, events=events, gui=gui, constructors=constructors,
                                   finds=finds, ancestries=ancestries, observations=observations,
                                   thread_readers=(dispatcher_threads, child_threads, process_threads),
                                   user=user, handle=handle)

    def test_native_only_failure_observes_after_original_assertion_and_keeps_late_paint_a_failure(self):
        run = self.exercise_outcome()
        self.assertEqual(run.constructors.call_count, 1)
        self.assertEqual(run.finds.call_count, 1)
        self.assertEqual(run.user.FindWindowW.call_count, 1)
        self.assertEqual(run.ancestries.call_count, 1)
        self.assertEqual(run.observations.call_args_list, [unittest.mock.call(run.handle)] * 11)
        self.assertEqual([event[1] for event in run.events if event[0] == 'sleep' and event[2]], [1] * 10)
        self.assertEqual(run.gui.screenshot.call_count, 13)
        self.assertNotIn('visible-response-to-input', run.result['checks'])

    def test_native_only_success_is_fixed_before_summary_and_adds_no_waits_or_screenshots(self):
        run = self.exercise_outcome(success=True)
        self.assertEqual(run.constructors.call_count, 1)
        self.assertEqual(run.finds.call_count, 1)
        self.assertEqual(run.ancestries.call_count, 1)
        self.assertEqual(run.observations.call_count, 1)
        self.assertEqual(run.gui.screenshot.call_count, 2)
        self.assertFalse([event for event in run.events if event[0] == 'sleep' and event[2]])
        self.assertIn('visible-response-to-input', run.result['checks'])

    def test_native_only_diagnostic_errors_preserve_original_assertion(self):
        run = self.exercise_outcome(broken=True)
        self.assertTrue(run.result['diagnosticErrors'])
        self.assertEqual(run.finds.call_count, 1)
        self.assertEqual([event[1] for event in run.events if event[0] == 'sleep' and event[2]], [1] * 10)
        self.assertEqual(run.gui.screenshot.call_count, 13)

    def test_native_only_thread_errors_preserve_both_outcomes_and_do_not_stop_later_evidence(self):
        for success in (False, True):
            with self.subTest(success=success):
                run = self.exercise_outcome(success=success, thread_errors=True)
                self.assertEqual({error['label'] for error in run.result['diagnosticErrors']},
                                 {'native-only-dispatcherThreads', 'native-only-childThreads', 'native-only-processThreads'})
                self.assertEqual(run.gui.screenshot.call_count, 2 if success else 13)
                self.assertEqual(run.observations.call_count, 1 if success else 11)
                self.assertEqual([event[1] for event in run.events if event[0] == 'sleep' and event[2]],
                                 [] if success else [1] * 10)

    def test_native_only_disabled_or_nonwindows_has_no_diagnostic_side_effects(self):
        for options in [{'enabled': False, 'legacy': False}, {'platform': 'darwin'}, {'platform': 'linux'}]:
            with self.subTest(options=options):
                run = self.exercise_outcome(**options)
                run.constructors.assert_not_called()
                run.finds.assert_not_called()
                run.ancestries.assert_not_called()
                run.observations.assert_not_called()
                run.gui.position.assert_not_called()
                self.assertEqual(run.gui.screenshot.call_count, 3)
                self.assertFalse([event for event in run.events if event[0] == 'sleep' and event[2]])

    def test_native_only_rejects_a_window_outside_the_launched_process_tree(self):
        run = self.exercise_outcome(ownership=False)
        self.assertEqual(run.finds.call_count, 1)
        self.assertEqual(run.ancestries.call_count, 1)
        self.assertTrue(run.result['diagnosticErrors'])
        self.assertEqual(run.gui.screenshot.call_count, 3)
        self.assertFalse([event for event in run.events if event[0] == 'sleep' and event[2]])

    def test_native_only_reused_hwnd_never_redirects_samples_or_crops_another_process(self):
        run = self.exercise_outcome(reused=True)
        self.assertEqual(run.finds.call_count, 1)
        self.assertEqual(run.user.FindWindowW.call_count, 1)
        self.assertEqual(run.observations.call_args_list, [unittest.mock.call(run.handle)] * 11)
        self.assertEqual(run.gui.size.call_count, 3, 'only original assertion screenshots may be cropped')
        self.assertTrue(all(not row['sameOriginalWindow'] for row in run.result['windowReadings'][1:]))

    def test_native_only_rejects_pid_reuse_between_discovery_and_the_first_state_read(self):
        run = self.exercise_outcome(initial_reused=True)
        self.assertEqual(run.finds.call_count, 1)
        self.assertEqual(run.ancestries.call_count, 1)
        self.assertEqual(run.observations.call_args_list, [unittest.mock.call(run.handle)])
        self.assertEqual(run.gui.screenshot.call_count, 3)
        self.assertFalse([event for event in run.events if event[0] == 'sleep' and event[2]])
        self.assertTrue(run.result['diagnosticErrors'])
        self.assertFalse(run.result['windowReadings'][0]['sameOriginalWindow'])
        self.assertEqual(run.result['windowReadings'][0]['originalPid'], 77)
        self.assertEqual(run.result['windowReadings'][0]['pid'], 88)

    def test_post_failure_observation_stops_when_its_remaining_time_cannot_cover_another_wait(self):
        from PIL import Image
        clock = [0.0]
        state = {'hwnd': 123, 'pid': 77, 'isWindow': True, 'visible': True, 'bounds': [0, 0, 2, 2]}
        gui = Mock()
        gui.size.return_value = SimpleNamespace(width=2)
        def screenshot():
            clock[0] += 0.25
            return Image.new('RGB', (2, 2))
        def sleep(seconds):
            clock[0] += seconds
        gui.screenshot.side_effect = screenshot
        with tempfile.TemporaryDirectory() as directory:
            result = {'ok': False, 'error': 'original assertion'}
            diagnostic = desktop.WindowsWindowDiagnostics(Path(directory), result)
            diagnostic.handle, diagnostic.pid = 123, 77
            shots = []
            with patch.object(desktop.time, 'monotonic', side_effect=lambda: clock[0]), \
                    patch.object(desktop.time, 'sleep', side_effect=sleep) as sleeps, \
                    patch.object(desktop, 'windows_window_state', return_value=state) as observations:
                diagnostic.after_failure(gui, shots, samples=10, deadline=2.75)
            self.assertEqual([call.args for call in sleeps.call_args_list], [(1,), (1,)])
            self.assertEqual(observations.call_args_list, [unittest.mock.call(123)] * 2)
            self.assertEqual(gui.screenshot.call_count, 2)
            self.assertEqual(len(shots), 2)
            self.assertLessEqual(clock[0], 2.75)
            self.assertEqual((result['ok'], result['error']), (False, 'original assertion'))


class WindowsThreadDiagnosticTests(unittest.TestCase):
    def enumerate_threads(self, records, *, children=False, cycle=False):
        from ctypes import wintypes
        parent = 0x1234567887654000
        handles = [row[0] for row in records]
        owners = {row[0]: row[1:] for row in records}
        sequence = handles + ([handles[0]] if cycle else [0])
        def owner(handle, pointer):
            pid, thread_id = owners[handle]
            pointer._obj.value = pid
            return thread_id
        user = SimpleNamespace(FindWindowExW=Mock(side_effect=sequence),
                               GetWindowThreadProcessId=Mock(side_effect=owner))
        with patch.object(ctypes, 'windll', SimpleNamespace(user32=user), create=True):
            result = desktop.windows_child_threads(77, 99, parent) if children else desktop.windows_dispatcher_threads(77, 99)
        expected_parent = parent if children else ctypes.c_void_p(-3).value
        expected_class = 'ContainerViewClass' if children else 'MessageWindowClass'
        for index, call in enumerate(user.FindWindowExW.call_args_list):
            actual_parent, previous, class_name, title = call.args
            self.assertEqual(actual_parent.value, expected_parent)
            self.assertEqual(previous, 0 if index == 0 else handles[index - 1])
            self.assertEqual(class_name, expected_class)
            self.assertIsNone(title)
        self.assertIs(user.FindWindowExW.restype, wintypes.HWND)
        self.assertEqual(user.GetWindowThreadProcessId.argtypes,
                         [wintypes.HWND, ctypes.POINTER(wintypes.DWORD)])
        return result, user

    def test_dispatcher_and_direct_child_reads_filter_pid_and_preserve_full_hwnd(self):
        base = 0x1234567887654321
        records = [(base, 77, 99), (base + 1, 88, 99), (base + 2, 77, 100)]
        for children in (False, True):
            with self.subTest(children=children):
                result, user = self.enumerate_threads(records, children=children)
                windows = result['children' if children else 'dispatchers']
                self.assertEqual([window['hwnd'] for window in windows], [base, base + 2])
                self.assertEqual([window['pid'] for window in windows], [77, 77])
                self.assertEqual([window['threadId'] for window in windows], [99, 100])
                self.assertEqual(result['windowsExamined'], 3)
                self.assertFalse(result['truncated'])
                self.assertFalse(result['cycleDetected'])
                self.assertEqual(user.FindWindowExW.call_count, 4)
                if children:
                    self.assertTrue(result['childFound'])
                    self.assertFalse(result['allChildrenMatchWindowThread'])
                else:
                    self.assertTrue(result['windowThreadMatchesDispatcher'])

    def test_foreign_process_threads_cannot_establish_a_match(self):
        for children in (False, True):
            with self.subTest(children=children):
                result, _ = self.enumerate_threads([(123, 88, 99)], children=children)
                self.assertEqual(result['children' if children else 'dispatchers'], [])
                self.assertIsNone(result['allChildrenMatchWindowThread' if children else 'windowThreadMatchesDispatcher'])
                if children:
                    self.assertFalse(result['childFound'])

    def test_window_thread_enumeration_caps_native_reads_even_when_more_windows_exist(self):
        records = [(1000 + i, 77, 99) for i in range(65)]
        for children in (False, True):
            with self.subTest(children=children):
                result, user = self.enumerate_threads(records, children=children)
                self.assertEqual(user.FindWindowExW.call_count, 64)
                self.assertEqual(user.GetWindowThreadProcessId.call_count, 64)
                self.assertEqual(result['windowsExamined'], 64)
                self.assertTrue(result['truncated'])
                self.assertFalse(result['cycleDetected'])
                self.assertEqual(len(result['children' if children else 'dispatchers']), 64)

    def test_window_thread_enumeration_stops_on_a_cycle_without_rereading_the_owner(self):
        for children in (False, True):
            with self.subTest(children=children):
                result, user = self.enumerate_threads([(123, 77, 99), (456, 77, 100)],
                                                     children=children, cycle=True)
                self.assertEqual(user.FindWindowExW.call_count, 3)
                self.assertEqual(user.GetWindowThreadProcessId.call_count, 2)
                self.assertEqual(result['windowsExamined'], 2)
                self.assertTrue(result['truncated'])
                self.assertTrue(result['cycleDetected'])

    def test_process_thread_snapshot_is_bounded_hidden_and_labels_creation_order_as_inference(self):
        threads = [{'threadId': 100, 'startTimeUtc': '2026-10-22T01:02:04Z'},
                   {'threadId': 98, 'startTimeUtc': None, 'error': 'StartTime unavailable'},
                   {'threadId': 99, 'startTimeUtc': '2026-10-22T01:02:03Z'}]
        payload = {'pid': 77, 'threads': threads, 'totalThreads': 3, 'truncated': False}
        with patch.object(desktop.subprocess, 'run', return_value=SimpleNamespace(stdout=json.dumps(payload))) as run:
            snapshot = desktop.windows_thread_snapshot(77, 99)
        run.assert_called_once()
        args, kwargs = run.call_args
        command = args[0]
        self.assertEqual(command[:5], ['powershell', '-NoLogo', '-NoProfile', '-NonInteractive', '-Command'])
        self.assertIn('Get-Process -Id 77 ', command[5])
        self.assertRegex(command[5], r'Select-Object\s+-First\s+256\b')
        self.assertEqual(kwargs, {'capture_output': True, 'text': True, 'check': True,
                                  'timeout': 3, 'creationflags': 0x08000000})
        self.assertEqual(snapshot['threads'], threads)
        self.assertEqual(snapshot['earliestObservedThreadId'], 99)
        self.assertTrue(snapshot['windowThreadMatchesEarliestObserved'])
        self.assertIn('candidate', snapshot['inference'])
        self.assertIn('missing or terminated', snapshot['inference'])

    def test_missing_thread_start_times_leave_creation_order_unknown(self):
        payload = {'pid': 77, 'threads': [{'threadId': 99, 'startTimeUtc': None, 'error': 'access denied'}]}
        with patch.object(desktop.subprocess, 'run', return_value=SimpleNamespace(stdout=json.dumps(payload))):
            snapshot = desktop.windows_thread_snapshot(77, 99)
        self.assertIsNone(snapshot['earliestObservedThreadId'])
        self.assertIsNone(snapshot['windowThreadMatchesEarliestObserved'])

    def test_process_thread_timeout_and_command_errors_propagate_without_retry(self):
        for error in (subprocess.TimeoutExpired('powershell', 3),
                      subprocess.CalledProcessError(1, 'powershell', stderr='process exited')):
            with self.subTest(error=type(error).__name__), \
                    patch.object(desktop.subprocess, 'run', side_effect=error) as run:
                with self.assertRaises(type(error)) as raised:
                    desktop.windows_thread_snapshot(77, 99)
                self.assertIs(raised.exception, error)
                run.assert_called_once()
                self.assertEqual(run.call_args.kwargs['timeout'], 3)
                self.assertEqual(run.call_args.kwargs['creationflags'], 0x08000000)

    def test_process_thread_snapshot_rejects_bad_json_wrong_pid_and_wrong_shape(self):
        for payload, error in [('not json', json.JSONDecodeError),
                               ('[]', RuntimeError),
                               (json.dumps({'pid': 88, 'threads': []}), RuntimeError),
                               (json.dumps({'pid': 77, 'threads': {}}), RuntimeError)]:
            with self.subTest(payload=payload), \
                    patch.object(desktop.subprocess, 'run', return_value=SimpleNamespace(stdout=payload)):
                with self.assertRaises(error):
                    desktop.windows_thread_snapshot(77, 99)


class CleanupTests(unittest.TestCase):
    @unittest.skipIf(sys.platform == 'win32', 'POSIX detached process groups')
    def test_launcher_can_clean_up_its_detached_app(self):
        with tempfile.TemporaryDirectory() as directory:
            ready = Path(directory) / 'ready'
            cleaned = Path(directory) / 'cleaned'
            script = '''
import os, signal, subprocess, sys, time
from pathlib import Path
child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'], start_new_session=True)
def cleanup(*_):
    os.killpg(child.pid, signal.SIGTERM)
    child.wait(timeout=5)
    Path(sys.argv[2]).write_text('cleaned')
    sys.exit(0)
signal.signal(signal.SIGTERM, cleanup)
Path(sys.argv[1]).write_text(str(child.pid))
while True: time.sleep(0.1)
'''
            parent = subprocess.Popen([sys.executable, '-c', script, str(ready), str(cleaned)], start_new_session=True)
            try:
                deadline = time.monotonic() + 10
                while not ready.exists() and time.monotonic() < deadline:
                    time.sleep(0.05)
                self.assertTrue(ready.exists(), 'fixture did not start')
                stop(parent)
                self.assertEqual(parent.returncode, 0)
                self.assertEqual(cleaned.read_text(), 'cleaned')
            finally:
                if parent.poll() is None:
                    os.killpg(parent.pid, signal.SIGKILL)
                    parent.wait()
                if ready.exists():
                    try:
                        os.killpg(int(ready.read_text()), signal.SIGKILL)
                    except ProcessLookupError:
                        pass


class AppExitTests(unittest.TestCase):
    def test_rust_stack_overflow_is_not_hidden_by_watch_mode(self):
        # Actual Windows x64 source run 38714107840. The watcher remained
        # alive for ten minutes after its child exited before creating a window.
        log = """[electrobun dev --watch] Watching for changes...
Child process spawned with PID 6396
thread 'main' has overflowed its stack
Child process exited with code: 3221225725
"""
        self.assertIn('stack overflow', app_failure(log))
        self.assertIsNone(app_failure('Child process spawned with PID 6396'))

    def test_clean_early_exit_is_not_a_running_app(self):
        self.assertIsNotNone(app_failure('Child process exited with code: 0'))


class CounterImageTests(unittest.TestCase):
    # Crops from the actual Windows smoke run 38688347101: zero at startup,
    # then one after a keyboard increment. No DOM or generated reference image.
    def setUp(self):
        from PIL import Image
        fixtures = Path(__file__).parent / 'fixtures'
        self.zero = Image.open(fixtures / 'counter-zero.png').convert('RGB')
        self.one = Image.open(fixtures / 'counter-one.png').convert('RGB')

    def test_real_counter_increment_changes_pixels(self):
        self.assertGreater(counter_difference(self.zero, self.one), 2)

    def test_unchanged_counter_cannot_pass_increment(self):
        self.assertEqual(counter_difference(self.zero, self.zero.copy()), 0)

    def test_real_template_reset_survives_layout_shift(self):
        from PIL import Image
        fixtures = Path(__file__).parent / 'fixtures'
        # Actual Linux captures from run 38694841883 before and after reset.
        initial = Image.open(fixtures / 'template-counter-zero.png')
        reset = Image.open(fixtures / 'template-counter-reset.png')
        self.assertEqual(counter_difference(initial, reset), 0)

    def test_native_font_reset_tolerates_subpixel_edges(self):
        from PIL import Image
        fixtures = Path(__file__).parent / 'fixtures'
        # Real macOS source run 38714107840: the visible event log confirms
        # increment to 1 and reset to 0; layout shifts change antialiased edges.
        initial = Image.open(fixtures / 'macos-counter-zero.png')
        incremented = Image.open(fixtures / 'macos-counter-one.png')
        reset = Image.open(fixtures / 'macos-counter-reset.png')
        self.assertGreater(counter_difference(initial, incremented), 2)
        self.assertLess(counter_difference(initial, reset), 0.5)
        self.assertGreater(counter_difference(incremented, reset), 2)

    def test_blank_counter_is_not_a_valid_change(self):
        from PIL import Image
        with self.assertRaisesRegex(AssertionError, 'missing'):
            counter_difference(self.zero, Image.new('RGB', self.zero.size, '#13131c'))


class BunnyReadinessTests(unittest.TestCase):
    def setUp(self):
        from PIL import Image
        self.reference_path = Path(__file__).resolve().parents[2] / 'templates/bunny/src/mainview/assets/bunny.png'
        with Image.open(self.reference_path) as reference:
            self.reference = reference.convert('RGBA')
        self.fixtures = Path(__file__).parent / 'fixtures/bunny-readiness'

    def test_actual_host_captures_distinguish_bunny_from_console_text_and_later_paint(self):
        from PIL import Image
        positive = ['positive-macos-x64.png', 'positive-macos-arm64.png',
                    'positive-windows-arm64.png', 'positive-linux-x64.png',
                    'positive-linux-arm64.png', 'positive-windows-x64.png',
                    'positive-windows-x64-late.png']
        negative = ['negative-windows-x64-attempt2.png', 'negative-windows-x64-attempt3.png',
                    'negative-windows-x64-native-only.png']
        # The late capture is positive image evidence only: its original CI
        # interaction failed before painting. The manifest keeps that provenance.
        for expected, names in [(True, positive), (False, negative)]:
            for name in names:
                with self.subTest(fixture=name), Image.open(self.fixtures / name) as frame:
                    self.assertEqual(desktop.bunny_rendered(frame, self.reference), expected)

    def test_minimum_window_size_keeps_linux_bunny_separate_from_white_background(self):
        from PIL import Image
        # Bunny permits 100px windows. Diagonal antialiasing must not merge
        # its body with the white background when this real crop is smaller.
        with Image.open(self.fixtures / 'positive-linux-arm64.png') as frame:
            resized = frame.resize((100, 100), Image.Resampling.LANCZOS)
            self.assertTrue(desktop.bunny_rendered(resized, self.reference))

    def test_simple_bright_shapes_and_oversized_parenthesis_are_not_a_bunny(self):
        from PIL import Image, ImageDraw
        for shape in ['ellipse', 'rectangle', 'triangle', 'parenthesis']:
            with self.subTest(shape=shape):
                if shape == 'parenthesis':
                    # This exact portable capture fooled the outline-only
                    # detector; no installed font is needed to reproduce it.
                    with Image.open(self.fixtures / 'distractor-oversized-parenthesis.png') as frame:
                        self.assertFalse(desktop.bunny_rendered(frame, self.reference))
                    continue
                frame = Image.new('RGB', (200, 200), 'black')
                draw = ImageDraw.Draw(frame)
                if shape == 'ellipse':
                    draw.ellipse((80, 65, 120, 130), fill='white')
                elif shape == 'rectangle':
                    draw.rectangle((80, 65, 120, 130), fill='white')
                else:
                    draw.polygon([(100, 65), (120, 130), (80, 130)], fill='white')
                self.assertFalse(desktop.bunny_rendered(frame, self.reference))

    def exercise_wait(self, *, never_ready=False, unchanged=False):
        from contextlib import ExitStack
        from PIL import Image, ImageChops
        frame = Image.new('RGB', (160, 100), 'black')
        frame.paste('white', (0, 0, 80, 100))
        changed = ImageChops.invert(frame)
        clock = [0.0]
        ready = [False]
        actions = []
        sleep_times = []
        size = namedtuple('Size', 'width height')(160, 100)
        gui = SimpleNamespace(size=Mock(return_value=size), moveTo=Mock(), screenshot=Mock())
        ocr = SimpleNamespace(pytesseract=SimpleNamespace(tesseract_cmd='unused'))
        process = Mock()
        process.poll.return_value = None

        def sleep(seconds):
            sleep_times.append(seconds)
            clock[0] += seconds

        def move(*args, **kwargs):
            if not kwargs:
                self.assertFalse(actions)
                self.assertEqual(args, (2, 2), 'only the existing preparatory move may precede readiness')
                return
            self.assertTrue(ready[0], 'input action ran before Bunny pixels became ready')
            self.assertEqual(kwargs, {'duration': 0.3})
            actions.append(args)

        def screenshot():
            return changed if actions and len(actions) % 2 and not unchanged else frame

        def predicate(capture, reference):
            self.assertFalse(actions, 'readiness must precede the original interaction sequence')
            self.assertEqual(capture.size, frame.size)
            self.assertEqual(reference.convert('RGBA').tobytes(), self.reference.tobytes())
            ready[0] = not never_ready and detector.call_count >= 3
            return ready[0]

        gui.moveTo.side_effect = move
        gui.screenshot.side_effect = screenshot
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / 'reports'
            image_path = Path(directory) / 'src/mainview/assets/bunny.png'
            image_path.parent.mkdir(parents=True)
            image_path.write_bytes(self.reference_path.read_bytes())
            plan = {'name': 'bunny', 'title': 'Bunny', 'cwd': directory, 'output': str(output),
                    'command': ['unused'], 'readyImage': 'src/mainview/assets/bunny.png',
                    'actions': [{'move': [0.5, 0.5], 'expectChange': True, 'settle': 0},
                                {'move': [0.85, 0.5], 'expectChange': True, 'settle': 0}]}
            with ExitStack() as patches:
                patches.enter_context(patch.dict(sys.modules, {'pyautogui': gui, 'pytesseract': ocr}))
                patches.enter_context(patch.object(desktop.sys, 'platform', 'linux'))
                patches.enter_context(patch.object(desktop.subprocess, 'Popen', return_value=process))
                patches.enter_context(patch.object(desktop, 'stop'))
                patches.enter_context(patch.object(desktop, 'window', return_value=(0, 0, 160, 100)))
                patches.enter_context(patch.object(desktop.time, 'monotonic', side_effect=lambda: clock[0]))
                patches.enter_context(patch.object(desktop.time, 'sleep', side_effect=sleep))
                detector = patches.enter_context(patch.object(desktop, 'bunny_rendered', side_effect=predicate))
                if never_ready or unchanged:
                    with self.assertRaises(AssertionError) as raised:
                        desktop.inspect_app(plan)
                    self.assertTrue((output / 'failure.png').exists())
                    if unchanged:
                        self.assertEqual(str(raised.exception), 'Input did not produce a visible change')
                else:
                    desktop.inspect_app(plan)
            result = json.loads((output / 'result.json').read_text())
            return SimpleNamespace(result=result, actions=actions, elapsed=clock[0],
                                   sleeps=sleep_times, detector_calls=detector.call_count)

    def test_render_wait_blocks_both_original_actions_until_bunny_predicate_passes(self):
        run = self.exercise_wait()
        self.assertTrue(run.result['ok'])
        self.assertEqual(run.detector_calls, 3)
        self.assertEqual(run.actions, [(80.0, 50.0), (136.0, 50.0)])
        self.assertEqual(run.result['checks'].count('visible-response-to-input'), 2)
        self.assertEqual(run.sleeps, [2, 2, 2, 2, 0, 0])

    def test_render_wait_exhausts_original_thirty_seconds_before_any_input_actions(self):
        run = self.exercise_wait(never_ready=True)
        self.assertFalse(run.result['ok'])
        self.assertEqual(run.actions, [])
        self.assertNotIn('visible-response-to-input', run.result['checks'])
        self.assertEqual(run.sleeps[:2], [2, 2])
        self.assertEqual(sum(run.sleeps[2:]), 30)
        self.assertEqual(run.elapsed, 34)

    def test_ready_bunny_still_fails_original_visible_change_assertion_when_input_changes_nothing(self):
        run = self.exercise_wait(unchanged=True)
        self.assertFalse(run.result['ok'])
        self.assertEqual(run.result['error'], 'Input did not produce a visible change')
        self.assertEqual(run.actions, [(80.0, 50.0)])
        self.assertNotIn('visible-response-to-input', run.result['checks'])


class BunnyRotationTests(unittest.TestCase):
    def setUp(self):
        from PIL import Image
        reference_path = Path(__file__).resolve().parents[2] / 'templates/bunny/src/mainview/assets/bunny.png'
        with Image.open(reference_path) as reference:
            self.reference = reference.convert('RGBA')
        self.fixtures = Path(__file__).parent / 'fixtures/bunny-interaction'

    def frame(self, name):
        from PIL import Image
        with Image.open(self.fixtures / name) as frame:
            return frame.convert('RGB')

    def test_real_windows_rotations_change_recognized_body_geometry(self):
        before = self.frame('windows-arm64-before.png')
        center = self.frame('windows-arm64-center.png')
        corner = self.frame('windows-arm64-corner.png')
        # Captured successful inputs change 47% and 36% of the body union,
        # comfortably above the observer's 5% threshold without desktop pixels.
        self.assertGreater(desktop.bunny_rotation_difference(before, center, self.reference), 0.2)
        self.assertGreater(desktop.bunny_rotation_difference(center, corner, self.reference), 0.2)

    def test_failed_center_input_does_not_count_antialiasing_as_rotation(self):
        before = self.frame('windows-x64-neutral-before.png')
        after = self.frame('windows-x64-neutral-after.png')
        difference = desktop.bunny_rotation_difference(before, after, self.reference)
        # The actual failed pair differs by one body pixel, not a rotation.
        self.assertLess(difference, 0.01)
        self.assertEqual(desktop.bunny_rotation_difference(before, before, self.reference), 0)

    def test_opposite_diagonal_rotations_can_share_the_same_final_projection(self):
        lower_right = self.frame('linux-x64-lower-right.png')
        moving = self.frame('linux-x64-in-transition.png')
        upper_left = self.frame('linux-x64-upper-left.png')
        # These real captures show an input response, followed by an almost
        # identical front-face projection at the opposite diagonal. Flipping
        # both rotation signs can preserve the projected body geometry. The
        # scenario therefore needs a centered pose between tilted poses.
        self.assertGreater(desktop.bunny_rotation_difference(lower_right, moving, self.reference), 0.2)
        self.assertLess(desktop.bunny_rotation_difference(lower_right, upper_left, self.reference), 0.02)

    def test_animated_background_and_detached_sparks_cannot_pass_for_rotation(self):
        from PIL import ImageChops, ImageDraw, ImageStat
        before = self.frame('windows-arm64-center.png')
        after = before.copy()
        body = desktop.bunny_silhouette(before, self.reference)
        self.assertIsNotNone(body)
        left, top, right, bottom = body.getbbox()
        draw = ImageDraw.Draw(after)
        # Simulate another app repainting behind Bunny's transparent window.
        draw.rectangle((0, 0, left - 8, after.height - 1), fill=(55, 65, 75))
        draw.rectangle((right + 8, 0, after.width - 1, after.height - 1), fill=(75, 55, 65))
        # Random sparkle dots are not the connected rabbit body.
        draw.ellipse((right + 10, top + 4, right + 14, top + 8), fill='white')
        draw.ellipse((left - 16, bottom - 8, left - 12, bottom - 4), fill='white')
        self.assertGreater(max(ImageStat.Stat(ImageChops.difference(before, after)).mean), 0.1)
        self.assertEqual(desktop.bunny_rotation_difference(before, after, self.reference), 0)

    def test_disappearance_and_unpainted_baseline_are_not_rotation(self):
        from PIL import Image
        frame = self.frame('windows-arm64-center.png')
        blank = Image.new('RGB', frame.size, 'black')
        for before, after in [(frame, blank), (blank, frame), (blank, blank)]:
            with self.subTest(before_painted=before is frame, after_painted=after is frame):
                with self.assertRaisesRegex(AssertionError, 'silhouette is missing'):
                    desktop.bunny_rotation_difference(before, after, self.reference)

    def test_changed_capture_dimensions_do_not_count_as_rotation(self):
        from PIL import Image
        frame = self.frame('windows-arm64-center.png')
        with self.assertRaisesRegex(AssertionError, 'window size changed'):
            desktop.bunny_rotation_difference(frame, Image.new('RGB', (200, 200)), self.reference)


class SurfaceImageTests(unittest.TestCase):
    def test_visible_controls_do_not_hide_a_blank_gpu_surface(self):
        from PIL import Image, ImageDraw
        frame = Image.new('RGB', (1000, 700), 'white')
        ImageDraw.Draw(frame).text((10, 10), 'Surface ready - Toggle', fill='black')
        self.assertFalse(rendered_surface(frame, [0.08, 0.25, 0.60, 0.85]))

    def test_odin_lower_canvas_is_visible_without_counting_its_controls(self):
        from PIL import Image, ImageChops, ImageStat
        # Actual beta.17 macOS ARM capture: the fluid was rendered below the
        # old crop while the readiness text and controls were already visible.
        root = Path(__file__).parent
        scenario = subprocess.run([
            'node', '--input-type=module', '-e',
            "import { templateScenarios } from './scenarios.mjs'; "
            "console.log(JSON.stringify(templateScenarios.find(s => s.id === 'odin-fluid-wgpu')));",
        ], cwd=root, text=True, capture_output=True, check=True, timeout=10)
        region = json.loads(scenario.stdout)['gpuRegion']
        with Image.open(root / 'fixtures' / 'macos-odin-fluid-bottom-plume.png') as source:
            frame = source.convert('RGB')
        self.assertFalse(rendered_surface(frame, [0.08, 0.25, 0.85, 0.65]),
                         'The old observation crop excludes the rendered fluid')
        self.assertTrue(rendered_surface(frame, region))

        # Remove only the canvas between the original HUD and footer. A real
        # blank GPU surface must fail even with all the original controls intact.
        blank = frame.copy()
        blank.paste((0, 0, 0), (0, 109, frame.width, 594))
        changed = ImageChops.difference(frame, blank)
        self.assertIsNone(changed.crop((0, 0, frame.width, 109)).getbbox())
        self.assertIsNone(changed.crop((0, 594, frame.width, frame.height)).getbbox())
        self.assertGreater(max(ImageStat.Stat(blank).stddev), 10)
        self.assertFalse(rendered_surface(blank, region),
                         'Visible controls cannot substitute for a rendered GPU canvas')


class ButtonOCRTests(unittest.TestCase):
    def test_spark_webview_white_label_on_cyan_button(self):
        # Linux arm64 WebKitGTK. Sparse-page and band OCR both missed Count.
        from PIL import Image
        import pytesseract
        if os.environ.get('SMOKE_TESSERACT'):
            pytesseract.pytesseract.tesseract_cmd = os.environ['SMOKE_TESSERACT']
        with Image.open(Path(__file__).parent / 'fixtures' / 'spark-count.png') as frame:
            x, y = desktop.locate_text_pixels('Count', frame)
            self.assertTrue(32 < x < 143 and 26 < y < 74, (x, y))
            labels = [pytesseract.image_to_string(region, config=config)
                      for region, _, config, scale, _ in ocr_regions(frame) if scale > 1]
            self.assertIn('count:0', desktop.normalized_text(' '.join(labels)))


    def test_go_maze_click_targets_generate_button_not_speed_label(self):
        # Linux ARM64 release run 52065090738. Generate speed is at y=137.
        from PIL import Image
        import pytesseract
        if os.environ.get('SMOKE_TESSERACT'):
            pytesseract.pytesseract.tesseract_cmd = os.environ['SMOKE_TESSERACT']
        with Image.open(Path(__file__).parent / 'fixtures' / 'linux-go-maze.png') as frame:
            region = [0.76, 0.38, 1, 0.70]
            x, y = desktop.locate_text_pixels('Generate', frame, region)
            self.assertTrue(880 < x < 984 and 324 < y < 358, (x, y))
            # If the button vanishes, never fall back to the speed label.
            frame.paste('black', (880, 324, 985, 359))
            with self.assertRaisesRegex(AssertionError, 'Could not locate'):
                desktop.locate_text_pixels('Generate', frame, region)

    def test_windows_rust_cursor_label_and_coordinates(self):
        # Real Windows x64 run 38719590710: OCR read the label as ‘CURSOR.
        from PIL import Image
        import pytesseract
        if os.environ.get('SMOKE_TESSERACT'):
            pytesseract.pytesseract.tesseract_cmd = os.environ['SMOKE_TESSERACT']
        self.assertEqual(ocr_token('‘CURSOR'), 'cursor')
        frame = Image.open(Path(__file__).parent / 'fixtures' / 'windows-rust-cursor.png')
        data = pytesseract.image_to_data(frame, config='--psm 11', output_type=pytesseract.Output.DICT)
        labels = [i for i, word in enumerate(data['text']) if ocr_token(word) == 'cursor']
        self.assertTrue(labels, data['text'])
        i = labels[0]
        x = data['left'][i] + data['width'][i] / 2
        y = data['top'][i] + data['height'][i] / 2
        readout = frame.crop((round(x - 45), round(y + 5), round(x + 150), round(y + 45)))
        value = pytesseract.image_to_string(readout, config='--psm 6 -c tessedit_char_whitelist=0123456789,')
        self.assertEqual(value.strip().replace(' ', ''), '312,290')

    def test_colored_buttons_from_real_ci_screenshots(self):
        # macOS Zig and Linux Odin from published smoke run 38692395840.
        from PIL import Image
        import pytesseract
        if os.environ.get('SMOKE_TESSERACT'):
            pytesseract.pytesseract.tesseract_cmd = os.environ['SMOKE_TESSERACT']
        for fixture, label in [('zig-toggle.png', 'Toggle'), ('odin-resume.png', 'Resume'), ('windows-odin-pause.png', 'Pause')]:
            with self.subTest(label=label):
                frame = Image.open(Path(__file__).parent / 'fixtures' / fixture)
                # Maximized Windows bounds include an offscreen border.
                if label == 'Pause':
                    frame = frame.crop((-8, -8, frame.width+8, frame.height+8))
                texts = [pytesseract.image_to_string(region, config=config)
                         for region, _, config, _, _ in ocr_regions(frame)]
                self.assertIn(label, '\n'.join(texts))
                if label == 'Pause':
                    points = []
                    for region, top, config, scale, left in ocr_regions(frame):
                        data = pytesseract.image_to_data(region, config=config,
                                                        output_type=pytesseract.Output.DICT)
                        for i, word in enumerate(data['text']):
                            if word == 'Pause':
                                points.append((left + (data['left'][i] + data['width'][i]/2)/scale,
                                               top + (data['top'][i] + data['height'][i]/2)/scale))
                    self.assertTrue(any(554 < x < 631 and 62 < y < 105 for x, y in points), points)


class PublicDesktopTest(unittest.TestCase):
    def test_reject_invalid_input_and_ci_overrides(self):
        from e2e import desktop_plan
        spec = {'title': 'Counter', 'actions': [{'click': 'Count', 'expectText': 'Updated'}]}
        for invalid in [{'command': ['other']}, {'title': ''}, {'actions': []},
                        {'actions': [{'clickAt': [1, 0]}]}, {'actions': [{'move': [True, 0]}]},
                        {'actions': [{'key': 'enter', 'click': 'Go'}]},
                        {'actions': [{'expectTex': 'Updated'}]}, {'actions': [{'expectOutput': ''}]}]:
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                desktop_plan({**spec, **invalid}, Path('bin/launcher'), 'output')

    def test_os_window_selection_is_bound_to_launched_group(self):
        with patch.object(desktop.sys, 'platform', 'linux'), \
                patch.object(os, 'getpgid', create=True, side_effect=[222, 111, ProcessLookupError()]):
            self.assertFalse(desktop.owned_window_pid(123, 111))
            self.assertTrue(desktop.owned_window_pid(123, 111))
            self.assertFalse(desktop.owned_window_pid(123, 111))
        with patch.object(desktop.sys, 'platform', 'win32'), \
                patch.object(desktop, 'windows_process_ancestry', return_value={'verified': False}):
            self.assertFalse(desktop.owned_window_pid(123, 111))

    def test_packaged_launcher_log_input_and_cleanup(self):
        from e2e import desktop_plan
        from PIL import Image
        frame = Image.new('RGB', (300, 200), 'white')
        frame.paste('black', (0, 0, 100, 100))
        gui = Mock(KEYBOARD_KEYS=['enter'])
        gui.size.return_value = namedtuple('Size', 'width height')(300, 200)
        gui.screenshot.return_value = frame
        for key in ['enter', 'bad-key']:
            with self.subTest(key=key), tempfile.TemporaryDirectory() as folder:
                launcher = Path(folder) / 'My App' / 'bin' / 'launcher'
                spec = {'title': 'Counter', 'actions': [
                    {'clickAt': [0.5, 0.25], 'expectOutput': 'Clicked'},
                    {'key': key},
                ]}
                plan = desktop_plan(spec, launcher, folder)
                process = Mock(pid=42)
                process.poll.return_value = None

                def spawn(command, **options):
                    self.assertEqual(command, [str(launcher)])
                    self.assertEqual(options['cwd'], str(launcher.parent))
                    self.assertEqual(options['stderr'], subprocess.STDOUT)
                    print('Clicked', file=options['stdout'], flush=True)
                    return process

                with patch.dict(sys.modules, {'pyautogui': gui, 'pytesseract': Mock()}), \
                        patch.object(desktop.sys, 'platform', 'linux'), \
                        patch.object(desktop.subprocess, 'Popen', side_effect=spawn), \
                        patch.object(desktop, 'window', return_value=(0, 0, 300, 200)) as find, \
                        patch.object(desktop, 'stop') as cleanup, patch.object(desktop.time, 'sleep'):
                    if key == 'enter':
                        desktop.inspect_app(plan)
                        gui.press.assert_called_once_with('enter')
                    else:
                        with self.assertRaisesRegex(ValueError, 'Unknown key'):
                            desktop.inspect_app(plan)
                    cleanup.assert_called_once_with(process)
                    self.assertTrue(all(call.kwargs.get('root_pid') == 42 for call in find.call_args_list))
                    gui.click.assert_called_with(150, 50)
                result = json.loads((Path(folder) / 'result.json').read_text())
                self.assertEqual(result['ok'], key == 'enter')
                self.assertIn('output:Clicked', result['checks'])
                self.assertTrue((Path(folder) / result['screenshots'][0]).exists())


if __name__ == '__main__':
    unittest.main()
