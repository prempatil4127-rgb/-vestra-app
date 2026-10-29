import unittest
from storage_url import storage_url


class StorageURLTest(unittest.TestCase):
    base = 'https://project.supabase.co'

    def test_private_object(self):
        self.assertEqual(storage_url(self.base, 'tryon', 'user/photo.jpg'),
                         self.base + '/storage/v1/object/tryon/user/photo.jpg')

    def test_public_object_url(self):
        url = self.base + '/storage/v1/object/public/product-images/brand/photo.jpg'
        self.assertEqual(storage_url(self.base, 'product-images', url, True), url)

    def test_no_external_urls_or_credentials_outside_storage(self):
        for path in ['https://evil.test/a', 'https://127.0.0.1/a', '//evil.test/a',
                     self.base + '/rest/v1/rpc/confirm_payment',
                     self.base + '.evil.test/storage/v1/object/public/product-images/a',
                     self.base + '/storage/v1/object/public/product-images/../../a',
                     'user/%2e%2e/a', 'user/../a', 'user\\a', '/user/a']:
            with self.subTest(path=path), self.assertRaises(ValueError):
                storage_url(self.base, 'product-images', path, True)
        with self.assertRaises(ValueError):
            storage_url(self.base, 'tryon', self.base + '/storage/v1/object/tryon/u/a')

    def test_listed_photo_host(self):
        hosts = ('images.unsplash.com',)
        url = 'https://images.unsplash.com/photo-1?w=800&h=1000'
        self.assertEqual(storage_url(self.base, 'product-images', url, True, hosts), url)
        for bad in ['http://images.unsplash.com/a', 'https://images.unsplash.com:8443/a', 'https://x@images.unsplash.com/a',
                    'https://images.unsplash.com.evil.test/a', 'https://evil.test/a']:
            with self.subTest(url=bad), self.assertRaises(ValueError):
                storage_url(self.base, 'product-images', bad, True, hosts)
        with self.assertRaises(ValueError):  # never for private files, which carry the service key
            storage_url(self.base, 'tryon', url, False, hosts)


if __name__ == '__main__':
    unittest.main()
