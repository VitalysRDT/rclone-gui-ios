//
//  ChangelogView.swift
//  Rclone GUI — Views/Settings
//
//  Historique des versions (« Nouveautés ») accessible depuis Réglages.
//  Contenu bilingue FR/EN rendu en `verbatim` : il est localisé à la main
//  (FR pour les appareils français, EN sinon) et n'alimente donc PAS le
//  String Catalog — on évite tout reformatage du catalogue. Le contenu
//  reflète l'historique publié sur rclone.rougetet.com.
//

import SwiftUI

struct ChangelogView: View {
    private var useFrench: Bool {
        Locale.current.language.languageCode?.identifier == "fr"
    }

    private var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    var body: some View {
        Form {
            ForEach(Self.releases, id: \.version) { release in
                Section {
                    ForEach(Array((useFrench ? release.itemsFR : release.itemsEN).enumerated()), id: \.offset) { _, item in
                        Label {
                            Text(verbatim: item)
                                .font(.subheadline)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    header(for: release)
                }
            }
        }
        .navigationTitle(useFrench ? "Historique des versions" : "Version history")
        #if os(iOS)
        .rgInlineNavTitle()
        #endif
    }

    @ViewBuilder
    private func header(for release: Release) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: (useFrench ? "Version " : "Version ") + release.version)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
            if release.version == currentVersion {
                Text(verbatim: useFrench ? "ACTUELLE" : "CURRENT")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor, in: Capsule())
            }
            Spacer()
            Text(verbatim: useFrench ? release.dateFR : release.dateEN)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .textCase(nil)
    }

    private struct Release {
        let version: String
        let dateFR: String
        let dateEN: String
        let itemsFR: [String]
        let itemsEN: [String]
    }

    // Historique aligné sur rclone.rougetet.com (le plus récent en premier).
    private static let releases: [Release] = [
        Release(
            version: "2.1.3", dateFR: "Janvier 2027", dateEN: "January 2027",
            itemsFR: [
                "Dans un dossier, choisis « Importer depuis une URL » pour copier un fichier depuis un lien direct. Tu peux le renommer et suivre la copie dans Transferts.",
                "Pour connecter pCloud, choisis la région du compte et colle le code affiché par pCloud ou le jeton JSON de rclone.",
            ],
            itemsEN: [
                "Choose “Import from URL” in a folder to copy a file from a direct link. You can rename it and follow its progress in Transfers.",
                "To connect pCloud, choose your account region and paste the code shown by pCloud or your rclone JSON token.",
            ]
        ),
        Release(
            version: "2.1.2", dateFR: "Août 2026", dateEN: "August 2026",
            itemsFR: [
                "Domaines CDN personnalisés : un préfixe de chemin facultatif permet de retirer le nom du bucket renvoyé par Qiniu Kodo et d’autres stockages compatibles S3.",
                "Annulation PhotoSync : arrêtez une synchronisation en cours, videz l’index et la file locale, puis changez librement les albums ou le dossier de destination — les fichiers déjà envoyés restent sur le remote.",
                "Albums PhotoSync sur Mac : la sélection se met à jour immédiatement et seules les photos des albums choisis sont indexées et synchronisées, y compris après une ancienne indexation complète.",
                "Pause PhotoSync fiabilisée : elle interrompt désormais l’export Photos et le lot rclone en cours sans mettre en pause vos autres transferts.",
            ],
            itemsEN: [
                "Custom CDN domains: an optional path prefix can remove the bucket name returned by Qiniu Kodo and other S3-compatible storage providers.",
                "Cancel PhotoSync: stop an active sync, clear its local index and queue, then freely change the selected albums or destination folder — files already uploaded remain on the remote.",
                "PhotoSync albums on Mac: selections now update immediately, and only photos from the chosen albums are indexed and synced, including after an earlier full-library index.",
                "More reliable PhotoSync pause: it now interrupts the current Photos export and rclone batch without pausing your other transfers.",
            ]
        ),
        Release(
            version: "2.1.1", dateFR: "Août 2026", dateEN: "August 2026",
            itemsFR: [
                "Dossiers chiffrés : correction d’un problème où Rclone GUI ou Fichiers pouvait afficher un dossier crypt vide ou incomplet alors que ses fichiers étaient toujours présents.",
                "Envoi depuis Fichiers : les fichiers déposés dans un dossier chiffré sont maintenant préparés dans une zone temporaire sécurisée, puis le dossier s’actualise automatiquement.",
                "Fichiers plus réactif : les anciennes demandes sont nettoyées, les doublons regroupés et une erreur de listing ne peut plus faire passer un dossier pour vide.",
                "Liens publics : pour les remotes compatibles, générez un lien via rclone ou utilisez un domaine CDN personnalisé, puis copiez ou partagez l’URL en texte brut, Markdown ou HTML.",
                "Ajout plus visible sur iPhone : le nouveau bouton « + » permet de créer un dossier ou d’envoyer des fichiers, des dossiers, des photos et des vidéos directement depuis le navigateur.",
                "Chinois simplifié : l’intégralité du catalogue de chaînes est maintenant disponible en zh-Hans, avec une terminologie harmonisée dans les nouveaux parcours.",
                "Achat à vie : l’app distingue désormais l’accès permanent d’un abonnement renouvelable et rappelle qu’un abonnement Apple existant doit être annulé séparément.",
            ],
            itemsEN: [
                "Encrypted folders: fixed an issue where Rclone GUI or Files could show a crypt folder as empty or incomplete even though its files were still present.",
                "Uploads from Files: files dropped into an encrypted folder are now prepared in secure temporary storage, then the folder refreshes automatically.",
                "More responsive Files integration: old requests are cleaned up, duplicates are coalesced, and a listing error can no longer make a folder look empty.",
                "Public links: for supported remotes, generate a link through rclone or use a custom CDN domain, then copy or share the URL as plain text, Markdown, or HTML.",
                "More visible add action on iPhone: the new “+” button creates a folder or uploads files, folders, photos, and videos right from the browser.",
                "Simplified Chinese: the full string catalog is now available in zh-Hans, with consistent terminology throughout the new flows.",
                "Lifetime purchase: the app now distinguishes permanent access from a renewable subscription and reminds you that an existing Apple subscription must be cancelled separately.",
            ]
        ),
        Release(
            version: "2.1", dateFR: "Juillet 2026", dateEN: "July 2026",
            itemsFR: [
                "Modifier un remote : un nouvel écran « Gérer les remotes » (Réglages) permet de corriger un réglage ou de réautoriser un compte OAuth expiré sans tout recréer — vos mots de passe et jetons existants restent masqués.",
                "Remote Lens : jetez un œil à un fichier distant sans le télécharger — aperçu d'image avec ses données EXIF, et première page des PDF, récupérés par lecture partielle.",
                "Suppression réparée : supprimer un fichier ou un dossier, ou le mettre à la corbeille, fonctionne à nouveau — l'action restait sans effet.",
            ],
            itemsEN: [
                "Edit a remote: a new \"Manage remotes\" screen (Settings) lets you fix a setting or re-authorize an expired OAuth account without recreating everything — your existing passwords and tokens stay hidden.",
                "Remote Lens: peek at a remote file without downloading it — image preview with its EXIF data, and PDF first page, fetched through partial reads.",
                "Deletion fixed: deleting a file or folder, or moving it to the trash, works again — the action silently did nothing.",
            ]
        ),
        Release(
            version: "2.0", dateFR: "Juillet 2026", dateEN: "July 2026",
            itemsFR: [
                "Transparence « 0 appel maison » : un nouvel écran (Réglages → Transparence) prouve en direct que l'app ne contacte aucun serveur maison — et le binaire natif rclone est désormais reproductible et vérifiable par un tiers.",
                "Handoff : transférez votre configuration chiffrée d'un appareil à l'autre par QR code, AirDrop ou fichier.",
                "Ghost Vault : sauvegarde chiffrée de votre configuration rclone dans l'un de vos propres remotes.",
                "Téléchargements plus intelligents : gestion automatique selon le réseau, la batterie et la température, et téléchargements de dossiers fiabilisés (fini les gels sur iCloud Drive).",
                "iCloud Drive réparé : l'ajout de votre compte iCloud fonctionne à nouveau — connectez-vous avec votre mot de passe Apple ID habituel, l'app vous demande ensuite votre code de vérification (2FA).",
                "Synchro photo : les photos ignorées (supprimées, accès partiel, illisibles) sont enfin visibles, avec un bouton « Réessayer les ignorées » — fini le compteur qui plafonne sans explication.",
            ],
            itemsEN: [
                "Transparency, zero phone-home: a new screen (Settings → Transparency) proves live that the app contacts no home server — and the native rclone binary is now reproducible and independently verifiable.",
                "Handoff: move your encrypted configuration between devices via QR code, AirDrop or file.",
                "Ghost Vault: encrypted backup of your rclone configuration into one of your own remotes.",
                "Smarter downloads: automatic management based on network, battery and temperature, plus reliable folder downloads (no more freezes on iCloud Drive).",
                "iCloud Drive fixed: adding your iCloud account works again — sign in with your regular Apple ID password, then the app asks for your verification code (2FA).",
                "Photo sync: skipped photos (deleted, partial access, unreadable) are finally visible, with a \"Retry skipped\" button — no more counter stuck without explanation.",
            ]
        ),
        Release(
            version: "1.9.2", dateFR: "Juillet 2026", dateEN: "July 2026",
            itemsFR: [
                "Avancement des téléchargements de dossier : la barre de progression s'affiche enfin (la taille du dossier est pré-calculée avant le transfert).",
            ],
            itemsEN: [
                "Folder download progress: the progress bar is finally shown (the folder size is precomputed before the transfer starts).",
            ]
        ),
        Release(
            version: "1.9.1", dateFR: "Juin 2026", dateEN: "June 2026",
            itemsFR: [
                "Correctif : au premier lancement (notamment sur macOS), la création du tout premier remote via l'assistant pouvait échouer avec l'erreur « Catalogue rclone indisponible ». C'est corrigé — l'assistant « Nouveau remote » fonctionne dès le premier lancement.",
            ],
            itemsEN: [
                "Fix: on first launch (especially on macOS), creating your very first remote through the wizard could fail with a \"rclone catalog unavailable\" error. This is now fixed — the \"New remote\" wizard works right away.",
            ]
        ),
        Release(
            version: "1.9", dateFR: "Juin 2026", dateEN: "June 2026",
            itemsFR: [
                "Lecteur vidéo refondu : ouverture plus rapide et lecture bien plus robuste des fichiers 4K MKV/HEVC (nouveau moteur VLCKit 4), audio sans grésillement et meilleure sélection des pistes audio et des sous-titres.",
                "Picture-in-Picture vidéo : l'image continue dans une fenêtre flottante quand vous quittez l'app — avant, seul le son se poursuivait.",
                "« Ouvrir dans une autre app » fiabilisé (Infuse, VLC, nPlayer…) : le fichier est d'abord téléchargé puis transmis via le partage iOS, fini l'erreur d'ouverture du flux.",
                "Audio en arrière-plan : la musique, les podcasts et les livres audio continuent quand l'app passe en fond ou que l'écran se verrouille, avec les contrôles sur l'écran verrouillé.",
                "Mini-lecteur audio persistant : une barre « en cours de lecture » avec pochette reste visible pendant que vous naviguez ; touchez-la pour le lecteur plein écran (grande pochette, barre de progression, file de lecture).",
                "Visionneuse photo : ouvrez une image en plein écran et faites défiler vos photos d'un glissement, avec zoom (pincer / double-tap) et partage.",
                "Flows & automatisations : lancez la synchro photo, sauvegardez un dossier ou mettez les transferts en pause/reprise depuis Raccourcis et Siri — 100 % en local.",
                "Nouveaux réglages de lecture : audio en arrière-plan, PiP automatique et vitesse de lecture par défaut.",
                "Performances : application nettement plus fluide — moins de gels, navigation, vignettes et transferts optimisés.",
            ],
            itemsEN: [
                "Rebuilt video player: faster startup and far more robust playback of 4K MKV/HEVC files (new VLCKit 4 engine), crackle-free audio, and better audio-track and subtitle selection.",
                "Picture-in-Picture for video: the picture keeps playing in a floating window when you leave the app — previously only the sound continued.",
                "More reliable \"Open in another app\" (Infuse, VLC, nPlayer…): the file is downloaded first, then handed off via the iOS share sheet — no more stream-opening errors.",
                "Background audio: music, podcasts and audiobooks keep playing when the app goes to the background or the screen locks, with lock-screen controls.",
                "Persistent audio mini-player: a \"now playing\" bar with artwork stays visible while you browse; tap it for the full-screen player (large artwork, scrubber, play queue).",
                "Photo viewer: open an image full-screen and swipe through your photos, with pinch / double-tap zoom and sharing.",
                "Flows & automations: run photo sync, back up a folder, or pause/resume transfers from Shortcuts and Siri — fully on-device.",
                "New playback settings: background audio, automatic PiP and default playback speed.",
                "Performance: a noticeably smoother app — fewer freezes, with optimized browsing, thumbnails and transfers.",
            ]
        ),
        Release(
            version: "1.8", dateFR: "Juin 2026", dateEN: "June 2026",
            itemsFR: [
                "Transferts Pro : file d'attente avec nombre de transferts simultanés réglable, et réordonnancement par glisser-déposer.",
                "Pause et reprise transfert par transfert (plus seulement tout d'un coup), avec priorités et indicateur de file.",
                "Reprise automatique après une coupure réseau ou un redémarrage de l'app.",
                "Réglages réseau : limite de débit distincte en Wi-Fi et en cellulaire, et option « pause en cellulaire ».",
                "Logs de transfert exportables pour diagnostiquer un envoi ou un téléchargement.",
                "Création de dossier directement depuis le navigateur de fichiers.",
                "Nouvel écran « Historique des versions » dans les Réglages.",
                "Vue galerie : vignettes mieux alignées (fini les chevauchements sur petit écran).",
                "Corrections de stabilité et de fiabilité des transferts.",
            ],
            itemsEN: [
                "Pro Transfers: a queue with an adjustable number of simultaneous transfers, plus drag-and-drop reordering.",
                "Pause and resume each transfer individually (not just all at once), with priorities and a queue indicator.",
                "Automatic resume after a network drop or an app restart.",
                "Network settings: separate speed limits for Wi-Fi and cellular, plus a \"pause on cellular\" option.",
                "Exportable transfer logs to diagnose an upload or a download.",
                "Create a folder right from the file browser.",
                "New \"Version history\" screen in Settings.",
                "Gallery view: better-aligned thumbnails (no more overlapping on small screens).",
                "Stability and transfer reliability fixes.",
            ]
        ),
        Release(
            version: "1.7", dateFR: "Juin 2026", dateEN: "June 2026",
            itemsFR: [
                "Téléchargez des dossiers entiers en une fois (récursif).",
                "Raccourcis & Siri : ouvrez un remote ou lancez un envoi de fichier depuis l'app Raccourcis, grâce aux App Intents.",
                "Confidentialité renforcée : le cache média est effacé automatiquement au verrouillage par inactivité, et vous pouvez plafonner sa taille (éviction automatique).",
                "Transferts plus fiables : les transferts échoués sont relancés automatiquement, dans une limite raisonnable.",
                "Assistant guidé pour créer votre coffre chiffré « Crypt ».",
                "Journaux internes en direct pour diagnostiquer une connexion.",
                "Nouvel écran « Feuille de route » pour découvrir ce qui arrive.",
                "Améliorations de stabilité et de performance.",
            ],
            itemsEN: [
                "Download entire folders in one go (recursive).",
                "Shortcuts & Siri: open a remote or start a file upload from the Shortcuts app, powered by App Intents.",
                "Stronger privacy: the media cache is wiped automatically when the app locks on inactivity, and you can cap its size (automatic eviction).",
                "More reliable transfers: failed transfers are retried automatically, within a sensible limit.",
                "Guided assistant to set up your encrypted \"Crypt\" vault.",
                "Live internal logs to diagnose a connection.",
                "New \"Roadmap\" screen to see what's coming next.",
                "Stability and performance improvements.",
            ]
        ),
        Release(
            version: "1.6", dateFR: "Juin 2026", dateEN: "June 2026",
            itemsFR: [
                "Connexion par fichier : quand un backend exige un fichier pour s'authentifier (clé privée SSH, known_hosts, JSON de compte de service Google, certificat TLS…), importez-le directement depuis Fichiers — fini les chemins impossibles à saisir.",
                "Les identifiants importés sont copiés en sécurité sur l'appareil et ne sont jamais transmis ailleurs.",
                "Améliorations de stabilité et de performance.",
            ],
            itemsEN: [
                "Connect with a file: when a backend needs a file to sign in (SSH private key, known_hosts, Google service-account JSON, TLS certificate…), import it straight from Files — no more impossible-to-type paths.",
                "Imported credentials are copied securely on-device and never sent anywhere else.",
                "Stability and performance improvements.",
            ]
        ),
        Release(
            version: "1.5", dateFR: "Juin 2026", dateEN: "June 2026",
            itemsFR: [
                "Lecteur vidéo intégré multi-format (MKV, AVI, WebM, TS…) : sous-titres intégrés et fichiers externes, pistes audio, reprise là où vous étiez.",
                "Au choix : lecture dans l'app ou dans une app externe (Infuse, VLC).",
                "Galerie en grille avec vignettes pour photos et vidéos : bascule liste/grille, mode « Médias uniquement », génération des vignettes en Wi-Fi par défaut.",
                "Nouvelle option pour exclure les données de l'app des sauvegardes iCloud.",
                "Stabilité et performances.",
            ],
            itemsEN: [
                "Built-in multi-format video player (MKV, AVI, WebM, TS…): embedded and sidecar subtitles, audio tracks, resume where you left off.",
                "Your choice: play in-app or in an external app (Infuse, VLC).",
                "Grid gallery with thumbnails for photos and videos: list/grid toggle, \"Media only\" mode, Wi-Fi-only thumbnail generation by default.",
                "New option to exclude the app's data from iCloud backups.",
                "Stability and performance improvements.",
            ]
        ),
        Release(
            version: "1.4", dateFR: "Juin 2026", dateEN: "June 2026",
            itemsFR: [
                "Nouveaux clouds : Drime, Internxt et Filen (Internxt et Filen chiffrés de bout en bout).",
                "Panneau « où trouver vos identifiants » pour Pixeldrain, 1Fichier, ImageKit, Internet Archive, Gofile, Storj, NetStorage…",
                "Sélecteur de stockage pour les remotes composites (alias, union, combine) — fini la saisie manuelle de « remote:chemin ».",
                "Correction de la connexion aux remotes protégés par mot de passe (SFTP, FTP, WebDAV, SMB…).",
                "Remotes verrouillés masqués des Récents et Favoris.",
            ],
            itemsEN: [
                "New clouds: Drime, Internxt and Filen (Internxt and Filen are end-to-end encrypted).",
                "\"Where to get your credentials\" panel for Pixeldrain, 1Fichier, ImageKit, Internet Archive, Gofile, Storj, NetStorage…",
                "Storage picker for composite remotes (alias, union, combine) — no more typing \"remote:path\" by hand.",
                "Fixed connecting to password-protected remotes (SFTP, FTP, WebDAV, SMB…).",
                "Locked remotes hidden from Recents and Favorites.",
            ]
        ),
        Release(
            version: "1.3", dateFR: "Juin 2026", dateEN: "June 2026",
            itemsFR: [
                "Correctif important : l'import d'une configuration rclone chiffrée par mot de passe ne plante plus.",
                "Bouton « J'ai un code » pour utiliser des codes promo.",
                "Page « Contacter le développeur » dans Réglages → Support.",
                "Traduction anglaise complète de l'app + code source désormais public sur GitHub.",
            ],
            itemsEN: [
                "Important fix: importing a password-encrypted rclone configuration no longer crashes the app.",
                "\"I have a code\" button to redeem promo codes.",
                "\"Contact the Developer\" page in Settings → Support.",
                "Completed English translation across the whole app + source code now public on GitHub.",
            ]
        ),
        Release(
            version: "1.2", dateFR: "Juin 2026", dateEN: "June 2026",
            itemsFR: [
                "App macOS native (Mac Apple Silicon) : barre latérale et intégration Finder.",
                "Assistant guidé pour les remotes chiffrés (crypt) : choix du stockage, navigation jusqu'au dossier, mot de passe — sans saisie de chemin.",
                "Assistant d'ajout amélioré : bouton Retour et sélecteur de fichier natif pour importer rclone.conf.",
            ],
            itemsEN: [
                "Native macOS app (Apple Silicon Macs): sidebar layout and Finder integration.",
                "Guided wizard for encrypted (crypt) remotes: pick storage, browse to the folder, set a password — no manual path typing.",
                "Improved add-remote wizard: Back button and native file picker to import rclone.conf.",
            ]
        ),
        Release(
            version: "1.1", dateFR: "Mai 2026", dateEN: "May 2026",
            itemsFR: [
                "Localisation anglaise complète : l'interface suit la langue de l'appareil.",
                "Première ouverture plus fluide, stabilité et finitions.",
            ],
            itemsEN: [
                "Full English localization: the interface follows your device language.",
                "Smoother first-launch, stability and polish.",
            ]
        ),
        Release(
            version: "1.0", dateFR: "Mai 2026", dateEN: "May 2026",
            itemsFR: [
                "Première version publique : client rclone natif, 70+ backends, intégration Fichiers (File Provider), chiffrement crypt de bout en bout, sync photo, Face ID, zéro tracking.",
            ],
            itemsEN: [
                "First public release: native rclone client, 70+ backends, Files integration (File Provider), end-to-end crypt encryption, photo sync, Face ID, zero tracking.",
            ]
        ),
    ]
}

/// Présentation modale des « Nouveautés » à la première ouverture d'une nouvelle
/// version (déclenchée par `RootGateView` après déverrouillage). Réutilise
/// `ChangelogView` (le plus récent est en tête, badgé « ACTUELLE ») dans une
/// `NavigationStack` avec un bouton de fermeture.
struct WhatsNewSheet: View {
    @Environment(\.dismiss) private var dismiss

    private var useFrench: Bool {
        Locale.current.language.languageCode?.identifier == "fr"
    }

    var body: some View {
        NavigationStack {
            ChangelogView()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(useFrench ? "Continuer" : "Continue") { dismiss() }
                    }
                }
        }
    }
}
