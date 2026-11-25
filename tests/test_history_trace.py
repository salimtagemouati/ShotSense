import unittest,os,time,json
from unittest.mock import patch
from screenshot_manager.app_history import AppHistory
class Decisions(unittest.TestCase):
 def test_stale_poll_never_beats_creation(self):
  h=AppHistory();h.add(100,'ChatGPT');d=h.decide(102.01,'TextEdit');self.assertEqual(d['chosen_app'],'TextEdit');self.assertEqual(d['reason'],'history-missing-or-stale')
 def test_one_second_conflict_boundary(self):
  h=AppHistory();h.add(100,'TextEdit');self.assertEqual(h.decide(101,'Finder')['chosen_app'],'TextEdit');self.assertEqual(h.decide(101.0001,'Finder')['chosen_app'],'Finder')
 def test_activation_survives_poll_age(self):
  h=AppHistory();h.add(100,'TextEdit',kind='activation');self.assertEqual(h.decide(120,'Finder')['chosen_app'],'TextEdit')
 def test_newer_contradictory_poll_invalidates_event(self):
  h=AppHistory();h.add(100,'ChatGPT',kind='activation');h.add(104,'TextEdit');self.assertEqual(h.decide(104.5,'Finder')['chosen_app'],'TextEdit')
 def test_filename_second_is_ambiguous(self):
  h=AppHistory();h.add(99,'ChatGPT',kind='activation');h.add(100.2,'TextEdit',kind='activation');d=h.decide(100,'TextEdit');self.assertEqual(d['chosen_app'],'TextEdit');self.assertEqual(d['reason'],'ambiguous-regular-app-filename-second')
 def test_notification_in_capture_second_keeps_calculator(self):
  h=AppHistory();h.add(99,'Calculator',kind='activation',activation_policy='regular');h.add(100.2,'UserNotificationCenter',kind='activation',activation_policy='excluded')
  d=h.decide(100,'UserNotificationCenter');self.assertEqual(d['chosen_app'],'Calculator');self.assertFalse(d['filename_second_ambiguous']);self.assertEqual(len(h.samples),1)
 def test_accessory_polls_do_not_replace_regular_app(self):
  h=AppHistory();h.add(99,'Calculator',kind='activation',activation_policy='regular')
  for app in ['Clop','Spotlight','Dock','loginwindow']:
   h.add(100,app,kind='poll',activation_policy='excluded')
  self.assertEqual(h.decide(100.5,'')['chosen_app'],'Calculator');self.assertEqual(len(h.samples),1)
 def test_excluded_polls_still_measure_timer_gaps_without_app_names(self):
  h=AppHistory();h.add(99,'TextEdit',activation_policy='regular');h.add(100,'',activation_policy='excluded');h.add(101,'',activation_policy='excluded')
  self.assertEqual(h.trace(101)['sampling_gaps_previous_5m']['max'],1);self.assertEqual(len(h.samples),1)
 def test_excluded_ticks_expire_old_regular_history(self):
  h=AppHistory();h.add(100,'Calculator',kind='activation',activation_policy='regular');h.add(401,'',activation_policy='excluded');self.assertEqual(h.decide(401,'TextEdit')['chosen_app'],'TextEdit');self.assertFalse(h.samples)
 def test_stream_requires_explicit_regular_policy(self):
  from types import SimpleNamespace
  r,w=os.pipe();os.set_blocking(r,False);stream=os.fdopen(r,'rb');h=AppHistory();h.process=SimpleNamespace(stdout=stream)
  try:
   for value in [{'timestamp':99,'app':'Unverified'},{'timestamp':100,'app':'Calculator','activation_policy':'regular'},{'timestamp':100.2,'app':'Clop','activation_policy':'excluded'}]:os.write(w,(json.dumps(value)+'\n').encode())
   h.drain();self.assertEqual([s['app'] for s in h.samples],['Calculator'])
  finally:os.close(w);stream.close();h.process=None
 def test_neighbors_gap_and_clock_drift(self):
  h=AppHistory()
  for i in range(20):h.add(100+i,'TextEdit',monotonic=50+i)
  t=h.trace(110);self.assertEqual(len(t['nearest_before']),5);self.assertEqual(len(t['nearest_after']),5);self.assertEqual(t['sampling_gaps_previous_5m']['median'],1);self.assertEqual(t['max_wall_monotonic_delta'],0)
 def test_clock_reversal_clears_stale_events(self):
  h=AppHistory();h.add(200,'ChatGPT',kind='activation');h.add(100,'TextEdit');self.assertEqual(h.resolve(100),'TextEdit');self.assertEqual(h.clock_resets,1)
 def test_trace_has_explicit_offset_across_timezone_and_dst(self):
  previous=os.environ.get('TZ')
  try:
   for tz in ['UTC','America/New_York','Africa/Casablanca']:
    os.environ['TZ']=tz;time.tzset()
    for epoch in [1772953200,1793512800]:
     t=AppHistory().trace(epoch);from datetime import datetime
     self.assertEqual(datetime.fromisoformat(t['capture_timestamp']).timestamp(),epoch)
  finally:
   if previous is None:os.environ.pop('TZ',None)
   else:os.environ['TZ']=previous
   time.tzset()
if __name__=='__main__':unittest.main()
