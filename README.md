# DOCPHARMA

Dossier pharmaceutique du patient, géré par la pharmacie. Application web pensée pour le mobile et la tablette.

## Fonctions
- Plusieurs pharmacies, profils super admin, pharmacien titulaire, assistant et client patient ; chaque pharmacie voit ses patients et peut en partager avec une autre (lecture seule ou lecture et écriture, révocable).
- Fiche patient : identité, âge et tranche d'âge, téléphone, contact d'urgence, prescripteur, structure d'origine, date, terrain (grossesse, diabète, HTA…), allergies.
- Photo de profil par la caméra et galerie de plusieurs images (ordonnances, résultats, plaies) avec agrandissement.
- Constantes : poids, taille, IMC, tension, glycémie, pouls, température, avec alerte en couleur selon l'âge et l'état. Seuils modifiables dans l'application.
- Tableau de bord : alertes à traiter, patients à recontrôler, graphiques.

## Fonctionnement
- `index.html` : l'application réelle. Connexion par email et mot de passe, données dans Supabase (projet FAMMSIM, tables préfixées `dp_`), photos dans un espace de stockage privé (`dp-patient-files`).
- `demo.html` : la version de démonstration avec des patients fictifs, sans serveur.
- `supabase/migrations/` : schéma, règles d'accès (RLS) : chaque pharmacie ne voit que ses patients et ceux qu'on lui partage.
- `supabase/functions/admin-users` : fonction serveur (déployée sous le nom `dp-admin-users`) qui crée les comptes avec un mot de passe provisoire, retire un compte d'une pharmacie, réinitialise un mot de passe (super admin) et gère l'accès des clients patients.

## Profils
- **Super admin** : crée les pharmacies, gère leurs informations générales et tous les comptes, voit toutes les pharmacies, suspend ou réactive une pharmacie (motif et date conservés).
- **Pharmacien titulaire** : gère sa pharmacie (informations générales, seuils, équipe), partage des dossiers, crée l'accès de ses patients.
- **Assistant** : saisit les données (dossiers, constantes, photos, suivi des alertes).
- **Client patient** : consulte uniquement son dossier. Il se connecte avec son n° de dossier (`DP-AAAA-NNNNNN`) et un mot de passe ; aucun email n'est nécessaire. Il ne voit ni les alertes internes, ni les partages, ni le journal.

**Pharmacie suspendue** : lecture seule pour tous. La règle est appliquée par la base de données (`003_profils_suspension_patients.sql`), pas seulement par l'écran.

## Mise en ligne
Le site est servi par GitHub Pages depuis la branche `main`.
