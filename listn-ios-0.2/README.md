# listn. 0.2 — Free / Sunset Edition
Prototype iPhone natif SwiftUI, iOS 26 minimum. Catalogue Audius (pistes accessibles au streaming), AVPlayer, favoris locaux, Liquid Glass. Aucun abonnement musical prévu. Les titres protégés, réservés ou absents ne sont pas contournés. Les limites de l’API peuvent nécessiter une clé gratuite; aucune clé privée dans ce projet.

## Windows : générer le fichier IPA
1. Décompresser ce ZIP. Créer un dépôt GitHub public (les fichiers seront visibles de tous). Ne jamais y déposer de mot de passe, certificat ou clé privée. Les runners standard sont gratuits pour les dépôts publics selon les conditions GitHub.
2. À la racine du dépôt, mettre listn/, listn.xcodeproj/, .github/ et README.md. Attention, .github est indispensable. Utiliser Git ou GitHub Desktop si nécessaire.
3. Dans Actions > Construire listn. IPA, lancer Run workflow sur main si le build n’a pas démarré automatiquement.
4. Si la compilation réussit, télécharger l’artifact listn-0.2-ipa-non-signe et en extraire listn-0.2.ipa.
5. Installer AltStore Classic / AltServer depuis https://altstore.io/ en suivant https://faq.altstore.io/altstore-classic/how-to-install-altstore-windows. Dans AltStore > My Apps > +, sélectionner le fichier IPA. Activer le mode développeur iOS si demandé. Rafraîchir la signature chaque semaine. Ne jamais communiquer ton mot de passe Apple dans le chat.

## Limites
Code source et pipeline non compilés sur macOS dans cet environnement. API et lecture non testées sur iPhone. Pas de catalogue Spotify/Deezer, pas de téléchargement de pistes ni de contournement des accès. Lecture en arrière-plan configurée, commandes écran verrouillé non implémentées. Le fichier ZIP n’est pas un IPA. Aucun compte GitHub ou Apple n’a été modifié.
