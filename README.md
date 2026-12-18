# HappRouter

macOS kontrol paneli ve Xiaomi Mi Router 4C üzerindeki OpenWrt VPN kurulumu.

## Güncel kurulum (2 Aralık 2026)

- 2 Aralık kontrolünde yeni YandexPasarGuard aboneliğindeki Shadowsocks ve Hysteria2 profilleri router üzerinde doğrulandı. Shadowsocks etkin; Hysteria2 otomatik geçişte ikinci sıradadır. Altı Hysteria2 adı aynı sunucu yapılandırmasına işaret eder, dolayısıyla bağımsız altı yedek değildir. Çıkış IP testi ile YouTube ve Google HTTP 204 testleri başarılıydı. Abonelikteki 12 VLESS profili bu kurulumun yedek ekleme akışına dahil değil. Sağlayıcı bitiş tarihi bildirmiyor (`expire=0`).
- Router, OpenWrt 24.10.5 üzerinde squashfs içine yerleştirilmiş Sing-box istemcisiyle Hysteria2 ve Shadowsocks kullanır. Bu yerleşim, 64 MB RAM'li cihazda istemcinin geçici belleğe açılıp sonlanmasını önler.
- 26 Kasım kontrolünde Hey aboneliğindeki **London** Hysteria2, **Atlanta**, **Miami**, **Seattle** Shadowsocks 2022 ve güncel **Manchester** Hysteria2 profilleri router üzerinden doğrulandı. London etkin; yedek sırası Atlanta, Miami, Seattle, Manchester. Eski Manchester ile GlobalXM Shadowsocks artık çıkış vermediğinden otomatik sıradan çıkarıldı; dosyaları kurtarma için saklandı. [happ-sing-failover.sh](Scripts/happ-sing-failover.sh) iki dakikada bir çıkışı kontrol eder ve üst üste üç başarısız kontrolden sonra çalışan yedeğe geçer. Tümü çalışmazsa VPN koruması doğrudan WAN çıkışını engeller.
- Açılışta etkin sunucu üç çıkış testini geçemezse yedek araması hemen başlar. Normal kullanımda denetim iki dakikada bir sürer. Güncel abonelik `Subscription-Userinfo` başlığında bitiş tarihi bildirmiyor; bu bir haftalık erişim garantisi değildir.
- Router çıkışından `api.ipify.org` IP yanıtı alındı. YouTube ve Google bağlantı uçları HTTP 204 döndürdü; altı eşzamanlı YouTube isteği de başarılıydı. Android telefonda gerçek video oynatma testini kullanıcı yapacak.
- Wi-Fi `Asus2.0`, 2,4 GHz kanal **11**, 20 MHz. Önceki kanal 1 güçlü komşu ağla çakışıyordu. Kablo portları 100 Mbps tam çift yönlü çalışıyor. VPN durursa kablosuz istemcilerin doğrudan WAN'a çıkmasını güvenlik duvarı engeller.
- Fastly aboneliğinin sekiz Hysteria2 profili ve eski VLESS ile Shadowsocks 2022 profilleri özel router dosyalarında bulunur. İlk Fastly profilleri router üzerinden doğrulanmadığından otomatik geçiş listesinde yer almaz. Abonelik bağlantıları ve parolalar depoya eklenmez.

## Uygulama

Release sürümü **1.4**, [HappRouter.app](</Users/dadebay/Desktop/HappRouter.app>) ile masaüstünden açılır. Aynı sürüm `~/Applications/HappRouter.app` konumundadır.

VPN Ayarları sayfasında Hysteria2 içeren HTTPS abonelikleri veya `hysteria2://` bağlantıları eklenebilir. **Sunucuları getir** profilleri listeler; **En uygun sunucuyu bul** router çıkışını test eder ve kayıtlı profili geri yükler. **Router'a kur** çalışan adayları doğrulayıp kaydeder. **Yedek abonelik ekle** alanı karışık Hysteria2/Shadowsocks aboneliğinden router çıkışı doğrulanmış profilleri mevcut listenin sonuna ekler; çalışan profili değiştirmez. **VPN'i çalıştır** mevcut kayıtlı profili başlatır. Sunucu listesindeki ms değerleri son başarılı router çıkış testlerinin süresidir; canlı hız göstergesi değildir. Uygulama router'a `192.168.1.1` üzerinden SSH ile bağlanır; Mac kapalıyken router VPN'i kendi başına sürdürür.

**Router yardımcılarını güncelle** düğmesi betikleri ve zamanlayıcıları günceller; firmware veya abonelik profillerini değiştirmez. Abonelik bitiş tarihi bilinmiyorsa boş bırakılabilir. Tarih kaydedilirse süre dolduğunda normal internet moduna geçiş görevi çalışır.

### Başka ofise taşıma ve tanı

Router'ın WAN bağlantısı DHCP kullanır. Yeni ofisin internet kablosu WAN portuna takıldığında DHCP üzerinden adres ve çıkış rotası alırsa VPN, WAN hazır olana kadar bekleyip kendi kendine başlar. Mac'in Asus2.0 Wi-Fi ağına veya router LAN portuna bağlı olması ve `192.168.1.1` adresine ulaşması gerekir. Yeni ofisin WAN ağı da `192.168.1.0/24` ise router LAN'ıyla adres çakışır; tanı raporu bunu belirtir ve LAN ağının değiştirilmesi gerekir.

**Tanı ve Günlükler** sayfası router, WAN, VPN servisi ve VPN çıkışını ayrı gösterir. **Tanıyı yenile** güncel durumu ve son sistem olaylarını okur. **Raporu kopyala/kaydet** sorun giderme raporu hazırlar; abonelik parolaları rapora eklenmez. Router erişilemiyorsa Mac yönlendirmesi ve SSH hatası yine raporlanır. Router üzerindeki `/etc/happvpn/events.log` sınırlı boyutta tutulur ve güç kesintisinden sonra da kalır. Günlük tanı yedeği, aktif Sing-box yapılandırmasını, doğrulanmış sunucu sırasını, profil dosyalarını ve OpenWrt ayarlarını kök kullanıcıya özel arşive kaydeder.

## Geliştirme

```sh
python3 -m unittest discover -s Tests
swift build -c release
./Scripts/build-app.sh
```

Uygulama kaynakları [main.swift](Sources/HappRouterApp/main.swift), SSH denetleyicisi [routerctl.py](Scripts/routerctl.py), router servis betikleri `Scripts/` altındadır. Özel SSH anahtarı ve firmware geri dönüş yedekleri `~/.happ-router/backups/` altında tutulur. Gilroy fontları yerel kullanıcı klasöründen paketlenir; depoda bulunmaz.

Router'ın CPU'su tek çekirdeklidir. Hysteria2 bağlantı testi başarılı olsa da gerçek video hızı, sunucu ve internet hattına bağlıdır; telefon testi sonucu ayrıca gözlenmelidir. Wi-Fi hızını değerlendirirken önce router'a yerel bağlantıyı, sonra VPN üzerinden interneti ayrı ayrı ölçmek gerekir.

## iOS: Mine VPN

`ios/` klasörü, router olmadan iPhone'u doğrudan bağlayan uygulamadır. Gerekenler: Xcode, iOS 16 veya üstü iPhone ve **ücretli** Apple Developer hesabı (VPN izni ücretsiz hesapta verilmez).

```bash
brew install go xcodegen
ios/build-libbox.sh          # VPN motoru (sing-box); bir kez, birkaç dakika sürer
```

`ios/Signing.xcconfig` dosyasını kendi bilgilerinizle oluşturun. `APP_ID` size özel olmalı, başka hesaptaki kimlik kullanılamaz:

```
DEVELOPMENT_TEAM = XXXXXXXXXX
APP_ID = com.adiniz.minevpn
```

```bash
cd ios && xcodegen generate && open MineVPN.xcodeproj
```

Xcode'da Settings → Accounts bölümünden hesabınıza girin, üstten iPhone'unuzu seçip Run'a basın. iPhone'da Geliştirici Modu açık olmalı.

Depoda sunucu yoktur; uygulamada **Add server** ile abonelik linkinizi ekleyin. `android/app/src/vpn/assets/router_servers.txt` (hazır sunucular) ve `android/app/src/main/assets/crypt5-keys.json` (`happ://crypt5` linkleri için) varsa derleme sırasında uygulamaya eklenir. İkisi de gizlidir, depoya koymayın.
