# DOCPHARMA

Dossier pharmaceutique du patient, géré par la pharmacie. Application web pensée pour le mobile et la tablette.

## Fonctions
- Plusieurs pharmacies, profils super admin, pharmacien titulaire, assistant et client patient ; chaque pharmacie voit ses patients et peut en partager avec une autre (lecture seule ou lecture et écriture, révocable).
- Fiche patient : identité, âge et tranche d'âge, téléphone, contact d'urgence, prescripteur, structure d'origine, date, terrain (grossesse, diabète, HTA…), allergies.
- Date de naissance et âge liés : l'un remplit l'autre. Une date calculée depuis l'âge est marquée « estimée » (`dob_estimee`) et affichée « né vers 1992 ».
- Adresse : région, département, commune, quartier ou village à choisir dans une liste, ou à écrire s'ils n'y sont pas (`lieux.json`, `017_adresse_naissance.sql`). Un nom ajouté est reproposé dès qu'un dossier visible le contient. L'ancienne adresse libre reste dans « Précision ». Sources ANSD : communes du système de codification (décrets 2021-689 et 2021-855), quartiers et villages du répertoire des localités du recensement 2023 ; les accents ont été ajoutés pour les noms les plus courants.
- Groupe sanguin (ABO et rhésus, facultatif) : liste déroulante à la création et à la modification du dossier, affiché dans la fiche et dans l'espace du patient (`018_groupe_sanguin.sql`).
- Photo de profil par la caméra et galerie de plusieurs images (ordonnances, résultats, plaies) avec agrandissement.
- Constantes : poids, taille, IMC, tension, glycémie, pouls, température, avec alerte en couleur selon l'âge et l'état. Seuils modifiables dans l'application.
- Messagerie : le client patient écrit à sa pharmacie, l'appelle ou ouvre WhatsApp ; les professionnels s'écrivent entre eux ; envoi ciblé ou groupé.
- Rendez-vous : agenda de la pharmacie avec rappels, annuaire des organisations de santé, demande de rendez-vous à un conseiller, pour soi ou pour un proche.
- Liste des patients : date et heure d'enregistrement de chaque dossier, distinctes de la date de la dernière mesure ; derniers enregistrés en premier, ou par nom. L'accueil, la liste et les alertes se mettent à jour seuls (contrôle toutes les 20 s).
- Noms et prénoms affichés en majuscules dans toutes les listes (`escN` dans `index.html`), quelle que soit la façon dont ils ont été saisis. Affichage seulement : la base et les messages envoyés gardent la saisie d'origine.
- Tableau de bord : alertes à traiter, patients à recontrôler, graphiques.

## Fonctionnement
- `index.html` : l'application réelle. Connexion par email et mot de passe, données dans Supabase (projet FAMMSIM, tables préfixées `dp_`), photos dans un espace de stockage privé (`dp-patient-files`).
- `demo.html` : la version de démonstration avec des patients fictifs, sans serveur.
- `supabase/migrations/` : schéma, règles d'accès (RLS) : chaque pharmacie ne voit que ses patients et ceux qu'on lui partage.
- `supabase/functions/admin-users` : fonction serveur (déployée sous le nom `dp-admin-users`) qui crée les comptes avec un mot de passe provisoire, crée les conseillers, retire un compte d'une pharmacie, réinitialise un mot de passe (super admin) et gère l'accès des clients patients.

## Profils
- **Super admin** : crée les pharmacies, gère leurs informations générales et tous les comptes, voit toutes les pharmacies, suspend ou réactive une pharmacie (motif et date conservés).
- **Pharmacien titulaire** : gère sa pharmacie (informations générales, seuils, équipe), partage des dossiers, crée l'accès de ses patients.
- **Assistant** : saisit les données (dossiers, constantes, photos, suivi des alertes).
- **Client patient** : consulte uniquement son dossier. Il se connecte avec son n° de dossier (`DP-AAAA-NNNNNN`) et un mot de passe ; aucun email n'est nécessaire. Il ne voit ni les alertes internes, ni les partages, ni le journal.
- **Conseiller** : rattaché à un ou plusieurs services d'une organisation de santé. Il répond aux patients et fixe les rendez-vous ; il ne voit aucun dossier.

**Pharmacie suspendue** : lecture seule pour tous. La règle est appliquée par la base de données (`003_profils_suspension_patients.sql`), pas seulement par l'écran.

## Mot de passe oublié
- Bouton « Mot de passe oublié ? » sur l'écran de connexion, avec l'email ou le n° de dossier. La réponse est la même que le compte existe ou non.
- La demande apparaît sur le tableau de bord et dans Réglages : au titulaire (et au super admin) pour un client patient, au super admin seul pour un professionnel ou un conseiller, car son compte peut servir à d'autres applications.
- Le responsable vérifie l'identité puis génère un mot de passe provisoire ; la personne choisit le sien à la connexion. Aucun email n'est envoyé. Règles : `010_mot_de_passe_oublie.sql`.

## Messagerie
- **Patient et pharmacie** : une discussion par dossier, lue par toute l'équipe de la pharmacie. Un envoi à plusieurs patients arrive dans la discussion de chacun ; aucun ne voit les autres.
- **Professionnels** : message direct, groupe, ou message séparé à plusieurs personnes. On peut joindre ses collègues, les super admins et, entre titulaires, les autres pharmacies.
- Le super admin ne lit pas les échanges entre une pharmacie et ses patients. Un message envoyé n'est ni modifiable ni supprimable.
- **Pièces jointes** : fichiers de tout type, photos et messages vocaux (5 min), 10 par message. Images affichées dans la discussion et agrandissables, réduites avant l'envoi. Stockage privé `dp-msg-files` : 10 Mo par fichier, 200 Mo au total, 40 Mo par patient, car l'espace est partagé avec les autres applications (`007_messagerie_fichiers.sql`).
- **Aperçu** : images, PDF, Word (.docx) et texte s'ouvrent dans l'application, avant et après l'envoi. PDF.js et Mammoth sont chargés depuis jsDelivr au premier usage ; le fichier lui-même n'est transmis à aucun service. Les autres types se téléchargent.
- **Conservation : 3 mois.** Ensuite, textes et fichiers sont effacés définitivement, à la première ouverture de l'application par n'importe quel compte (`008_messagerie_conservation.sql`, fonction Edge `dp-msg-purge`, source dans `supabase/functions/msg-purge`). Les utilisateurs en sont informés dans la messagerie, avec un rappel 14 jours avant, et peuvent télécharger une discussion sur leur appareil.
- Pharmacie suspendue : messages relisibles, envoi fermé, sauf de l'équipe vers le super admin.
- Bouton WhatsApp : numéro WhatsApp de la pharmacie (Réglages), sinon son téléphone si c'est un mobile sénégalais. Ces échanges passent par WhatsApp et ne sont pas enregistrés dans DOCPHARMA.
- **WhatsApp groupé** : bouton au-dessus de chaque liste de patients ou de rendez-vous (patients et filtres, accueil, alertes, rendez-vous, agenda et liste du conseiller, nouveau message). Les destinataires sont ceux de la liste affichée ; on en retire, ou on en ajoute par une recherche sur le nom, le prénom, le téléphone ou le n° de dossier. Depuis « Nouveau message », la liste démarre vide. On écrit un texte avec `{nom}`, `{pharmacie}`, `{rdv}`, puis les conversations s'ouvrent l'une après l'autre avec le message prêt : WhatsApp ne permet pas à un site d'envoyer seul. L'avancement est gardé dans l'onglet (identifiants seulement) pour reprendre si le téléphone recharge la page. Rien n'est enregistré dans DOCPHARMA. Absent si la pharmacie est suspendue.
- **SMS groupé** : même parcours, à côté de WhatsApp groupé, avec la messagerie du téléphone (numéro et forfait de l'utilisateur). Une personne à la fois, pour que personne ne voie les autres numéros. Accents retirés, nombre de SMS affiché. À faire depuis un téléphone. « Nouveau message » propose les deux pour tous les patients visibles, même sans accès à DOCPHARMA.
- **Fiche patient** : boutons SMS et WhatsApp à côté du téléphone, si le numéro est un mobile. On écrit le message, puis la messagerie ou WhatsApp s'ouvre avec le texte prêt.
- Nouveaux messages relevés toutes les 8 s dans la messagerie, 30 s ailleurs. Règles : `004_messagerie.sql`.

## Rendez-vous
- **Agenda de la pharmacie** : rendez-vous fixé ou à prendre, dans un lieu de l'annuaire ou écrit librement. Rappels au choix : 1 mois, 1 semaine, 3 jours avant.
- **Rappels** : affichés au patient dans l'application et envoyés en notification s'il les a activées ; il peut aussi ajouter le rendez-vous et ses rappels à l'agenda de son téléphone (fichier `.ics`), et la pharmacie a la liste des « patients à prévenir » avec WhatsApp et appel. Le texte WhatsApp ne cite ni le service ni le motif.
- **Annuaire** (Réglages, super admin) : organisation, services, conseillers. On désactive, on ne supprime pas.
- **Demande du patient** : il cherche un conseiller, lui écrit, pour lui ou pour un proche ; le conseiller fixe la date depuis la discussion. Un besoin noté par la pharmacie peut être confié au conseiller, qui en a alors la charge.
- **Pièces jointes** : vocal, photo ou fichier au moment de noter, demander ou fixer un rendez-vous ; un vocal seul suffit pour une demande. Mêmes limites que la messagerie. Gardées jusqu'à 3 mois après le rendez-vous. La pharmacie ne voit que celles qu'elle a jointes (`011_rendez_vous_fichiers.sql`).
- **Liste des rendez-vous** (conseiller) : tableau avec recherche et filtre par statut, icônes voir, modifier, reporter, annuler.
- **Agenda du service** (conseiller) : jour, semaine ou mois. On glisse un rendez-vous vers un autre jour ou une autre heure (appui long au doigt) ; une fenêtre permet d'ajuster date, heure et consignes avant d'enregistrer.
- **Rendez-vous hors circuit** : le conseiller ajoute lui-même un rendez-vous (liste, agenda, date ou case vide) pour une personne sans compte. Lui seul le voit ; il compte dans le maximum. Rien n'est envoyé automatiquement : la carte propose SMS, WhatsApp et l'appel (`015_rendez_vous_hors_circuit.sql`).
- **SMS** : texte prérempli et modifiable, sans service ni motif, avec le numéro d'information (`SMS_INFO` dans `index.html`), raccourci pour tenir dans un seul SMS (160 caractères), envoyé par le conseiller depuis la messagerie de son téléphone (son numéro, son forfait). L'invitation à demander un accès est ajoutée seulement s'il la coche, avec l'accord de la personne. DOCPHARMA n'enregistre pas l'envoi.
- **SMS automatiques** (rendez-vous sans compte, par l'API Orange SMS Senegal) : confirmation, changement, annulation et rappel 3 jours avant, seulement si la personne a donné son accord pour ce numéro. Envoi 2 minutes après l'enregistrement, entre 7 h et 21 h ; 3 SMS par jour et par personne, 200 par jour au total. **Coupés par défaut** : `update dp_sms_config set enabled = true;` les ouvre, `false` les coupe. File dans `018_sms_automatique.sql`, fonction Edge `dp-sms` (source dans `supabase/functions/sms`, déployée sans vérification de jeton), secrets `ORANGE_CLIENT_ID` et `ORANGE_CLIENT_SECRET`.
- **Maximum par jour** : réglé par service et par jour de la semaine par ses conseillers. Le décompte couvre tous les conseillers du service ; l'atteindre avertit sans bloquer.
- **Report et annulation en masse** : liste montrée avant de confirmer, tout ou rien ; chaque patient reçoit un message et le conseiller voit qui l'a lu (`012_agenda_service.sql`).
- **Confidentialité** : le conseiller voit le nom du patient, la discussion et les rendez-vous qu'il gère. La pharmacie voit les rendez-vous de son patient, mais ni la discussion ni ceux d'un proche.
- Les rendez-vous restent après l'effacement des messages à 3 mois. Règles : `009_rendez_vous.sql`.

## Notifications
- **Qui est prévenu** : le patient (message, rendez-vous fixé, modifié ou annulé, rappels), l'équipe de la pharmacie (message d'un patient ou d'un collègue), le conseiller (message, demande, annulation par le patient). Chacun les active sur son appareil, depuis l'accueil ou « Mon compte ».
- **Écran verrouillé** : texte fixe, sans nom, lieu, service, motif ni contenu du message.
- **Appareil partagé** : la déconnexion arrête les notifications ; le serveur n'envoie rien à une session fermée. « Se déconnecter » ne ferme que la session de cet appareil.
- **Rappels** : envoyés à 8 h (heure de Dakar), même si personne n'ouvre l'application (`pg_cron`).
- **iPhone et iPad** : iOS 16.4 au minimum, DOCPHARMA ajoutée à l'écran d'accueil depuis Safari.
- **Chiffre sur l'icône** : nombre de messages non lus, effacé après lecture. iPhone et ordinateur : `setAppBadge`. Android n'offre pas cette fonction aux sites : le téléphone compte les notifications affichées, donc il en reste une par message non lu (20 au plus), et selon la marque et ses réglages il montre un chiffre ou un point. Messages lus sur un autre appareil : le chiffre se corrige à l'ouverture ou au message suivant. Règles : `014_pastille_non_lus.sql`.
- **Technique** : `013_notifications.sql` (file d'envoi, rappels), fonction Edge `dp-push` (source dans `supabase/functions/push`, déployée avec `verify_jwt = false`), `sw.js`, `manifest.webmanifest`. La clé d'envoi est créée par la fonction à son premier appel et gardée dans Supabase Vault ; elle n'est jamais dans ce dépôt.

## Mise en ligne
Le site est servi par GitHub Pages depuis la branche `main`.
