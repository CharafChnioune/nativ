import sys
import unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'PythonDistribution' / 'Overlay'))
from nativ_video.catalog import profiles
from nativ_video.providers import build_provider
from nativ_generation.contracts import GenerationError, ProviderServices

class VideoCatalogTests(unittest.TestCase):
    def provider(self, name):
        return build_provider(next(p for p in profiles() if p['id'] == name), ProviderServices())

    def test_local_grid_and_no_hidden_rounding(self):
        p = self.provider('ltx-2.3-distilled-local')
        a = p.normalize({'model':'ltx-2.3-distilled-local','prompt':'boat','operation':'text_to_video','output_preset':'draft-landscape','audio_mode':'native_generated'})
        self.assertEqual((a['width'],a['height'],a['frame_count'],a['fps']), (704,448,97,24))
        self.assertEqual(a['audio_sample_rate'],48000)
        for patch in ({'frame_count':98}, {'height':480}, {'negative_prompt':'x'}, {'seed':True}, {'steps':8}, {'inputs':[{'input_id':'x','role':'first_frame'}]},
                      {'operation':'image_to_video','inputs':[{'input_id':'x','role':'first_frame'}]}):
            with self.subTest(patch=patch), self.assertRaises(GenerationError): p.normalize(dict(a, **patch))

    def test_ltx25_presets_image_to_video_and_heretic_sketch_profile(self):
        p = self.provider('ltx-2.5-distilled-local')
        a = p.normalize({'model':'ltx-2.5-distilled-local','prompt':'boat','operation':'image_to_video','output_preset':'hd-landscape',
                         'audio_mode':'native_generated','inputs':[{'input_id':'x','role':'first_frame'}]})
        self.assertEqual((a['width'],a['height'],a['frame_count'],a['fps']), (1280,704,121,24))
        with self.assertRaises(GenerationError): p.normalize(dict(a, frame_count=120))
        from nativ_video import workers
        self.assertEqual(workers.RUNTIMES['ltx25_mlx'], p.profile['runtime'])
        workers._validate(dict(a, audio_mode='native_generated'), 'ltx25_mlx')
        heretic = next(x for x in profiles() if x['id'] == 'ltx-2.3-distilled-heretic-local')
        stock = next(x for x in profiles() if x['id'] == 'ltx-2.3-distilled-local')
        self.assertEqual((heretic['runtime'], heretic['provider']), (stock['runtime'], stock['provider']))
        self.assertNotEqual(heretic['display_name'], stock['display_name'])

    def test_wan_rejects_last_frame_and_native_audio(self):
        p = self.provider('wan2.2-ti2v-5b-q8-local')
        base = {'model':p.profile['id'],'prompt':'boat','operation':'image_to_video','audio_mode':'silent','inputs':[{'input_id':'image','role':'first_frame'}]}
        a = p.normalize(base)
        self.assertEqual((a['width'],a['height'],a['frame_count'],a['flow_shift']),(832,480,81,3))
        with self.assertRaises(GenerationError): p.normalize(dict(base,audio_mode='native_generated'))
        with self.assertRaises(GenerationError): p.normalize(dict(base,inputs=base['inputs']+[{'input_id':'last','role':'last_frame'}]))

    def test_cloud_opt_in_and_unknown_provider_timing(self):
        p = self.provider('runway-gen4.5')
        with self.assertRaises(GenerationError): p.normalize({'prompt':'boat'})
        a = p.normalize({'prompt':'boat','allow_remote':True,'audio_mode':'silent'})
        self.assertIsNone(a['frame_count']); self.assertIsNone(a['fps'])
        with self.assertRaises(GenerationError): p.normalize({'prompt':'\U0001f600'*501,'allow_remote':True})
        with self.assertRaises(GenerationError): p.normalize({'prompt':'boat','allow_remote':True,'fps':24})

    def test_no_catalog_profile_claims_hardware_qualification(self):
        self.assertTrue(all(p['qualification'] != 'qualified' for p in profiles()))
        self.assertFalse(any('api_key' in str(p).lower() for p in profiles()))
