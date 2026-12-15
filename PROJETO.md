# Popcorn Time (fork do Bruno)

## Objetivo
App de Mac para ver filmes e séries por streaming de torrents, sem biblioteca em disco: Filmes (YTS + fontes extra) e Séries (Cinemeta), leitor nativo mpv, legendas PT, cache apagada no fim.

## Estado (15-Dez-2026)
- Instalado: `/Applications/Popcorn Time Nightly.app`, build de 7-Dez-2026 21:35 = commit `62e6520`.
- Auditoria de performance, UX e UI feita a 15-Dez (só leitura; nada alterado no código).
- Direção de UI dada pelo Bruno a 15-Dez: Liquid Glass, linguagem da Apple, segundo `~/projects/liquid-glass-macos-guide.md`.

## Auditoria de 15-Dez-2026: o que se mediu

Uso real, dos logs da app (`~/Library/Logs/app.popcorntime.nightly/PopcornTime.2026-12-09…14.log`):

| Comando | n | mediana (s) | p90 (s) | máx (s) |
|---|---|---|---|---|
| `episode_sources` | 12 | 2,19 | 11,31 | 15,50 |
| `stream_play` | 10 | 2,39 | 4,13 | 43,91 |
| `subtitle_sync` | 16 | 7,08 | 132 | 233 |
| `subtitles_list` | 10 | 0,79 | 0,99 | 1,56 |
| `yts_list_movies` | 5 | 0,80 | 0,84 | 0,96 |
| `providers` (API morta do popcorntime.app) | 5 | 0,59 | 1,07 | 1,09 |

- `subtitle_sync`: 16 chamadas, 6 erros, 8 sem conclusão, 2 aplicadas.
- `open_in_vlc`: 5 vezes em 10 reproduções.
- `PopcornTime.console.log` (gravação do tokio-console): 149,8 MB em 6 dias.

Interface (build servido com a ponte Tauri simulada, Chrome headless; `tools/auditoria/ui-probe.mjs`, capturas em `tools/auditoria/provas/`):
- Janela de origem 800×720: o primeiro cartaz começa aos 300 px (42% da altura é cabeçalho, pesquisa e 22 géneros).
- Capas: ficheiro de 230×345 px mostrado a 269 px CSS numa janela de 1440 (538 px reais em ecrã retina): 2,3× esticado.
- Barra de cima do leitor: 136 px (3 linhas) a 800 px de largura, 96 px a 1440.
- Trocar Filmes → Séries → Filmes repete `yts_list_movies` (a lista, a pesquisa e a posição perdem-se).
- Faixa do topo da ficha (filme e série) fica 48 px curta à direita: `max-width:100%` do Tailwind anula o `w-[calc(100%+3rem)]`.
- Bundle: JS 1,18 MB num só ficheiro, CSS 524 KB, 142 SVG de bandeiras, `intro.m4a` 1,7 MB.

## Próximo passo
Liquid Glass nativo no leitor (plano abaixo), à espera do «siga» do Bruno.

## Pedidos em aberto (15-Dez-2026)
- Botão para marcar episódios como vistos à mão, e favoritos. Hoje: «✓ visto» só aparece sozinho aos 92% do episódio (`lib/library.ts`, `WATCHED_RATIO`); existe «+ Ver depois» por filme/série, não há favoritos nem marcação manual.
- Pergunta do Bruno: trocar o Tauri por app nativa SwiftUI para ter o Liquid Glass completo. Por decidir. Factos medidos: o motor (`popcorntime-stream` + `popcorntime-yts-client`, 6175 linhas) não depende do Tauri; a interface em uso são 4275 linhas de TS/TSX; neste Mac só há Command Line Tools (Swift 6.4.4), sem Xcode.
- A biblioteca (progresso, Ver depois) vive no `localStorage` da WebView (`pt.library.v1`): numa app nativa tem de ser migrada para ficheiro.

## Plano Liquid Glass (motor da Apple, não CSS)
O guia é SwiftUI e a app é Tauri (React dentro de WKWebView): `glassEffect()` não existe na página. A via é a do Estúdio WOW (`~/projects/estudio-wow/src-tauri/src/vidro.rs` + `web/estudio-vidro.js`): `NSGlassEffectView` dentro de `NSGlassEffectContainerView`, por baixo da página transparente, nos retângulos que a página envia; fundo `NSVisualEffectView` `.behindWindow`.

1. Base nativa: `objc2-app-kit` 0.3.1 → ≥ 0.3.2 (feature `NSGlassEffectView`), feature `macos-private-api` + `"macOSPrivateApi": true`, janela `.transparent(true)`, módulo `glass.rs` portado do `vidro.rs`, comando `glass_apply`.
2. Ordem das vistas: fundo · vídeo mpv · vidro · página. Em `mpv_view.m` o vídeo passa a entrar por baixo do contentor de vidro, e o `drawsBackground` deixa de voltar a `YES` ao fechar o leitor.
3. Leitor: controlos em ilhas de vidro a flutuar sobre o filme (fechar + título · legendas · ações · barra de tempo), a esconder sozinhos; estado técnico (peers, MB/s, motor) num painel «i».
4. Catálogo: cabeçalho em ilhas sobre o fundo fosco, sem conteúdo a passar por baixo (o vidro nativo não amostra a página); géneros numa linha; grelha com `auto-fill`.
5. Fichas de filme/série: cor sólida do tema (uma folha por cima da página não pode ter vidro nativo).
6. Preferências: Vidro ligado/desligado, Fosco/Transparente; respeitar «Reduzir transparência».
7. Prova: script `tools/ver-vidro.sh` para o Bruno ver lado a lado, sem instalar por cima da app dele.

## Limites
- Um separador por catálogo: Filmes e Séries. Sem contas, onboarding nem região.
- Áudio original com legendas, nunca dobragens. Ficheiros pequenos (episódio ≈ 1 GB), cache apagada no fim.
- Trocar a app em `/Applications` e fazer push só com «avança» do Bruno.
- Nunca medir a rede enquanto ele está a ver um filme.
