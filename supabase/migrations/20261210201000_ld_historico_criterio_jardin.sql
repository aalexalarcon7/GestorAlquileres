-- Texto del criterio del vinculo JARDIN (solo configuracion; no toca registros financieros).
UPDATE public.libro_diario_historico_vinculos
   SET criterio = 'Diferencia con el Excel: centavos (máx. $ 0,27). La apertura del 26/11/2026 ($ 5.776.000,00) no incluye los $ 0,27 de centavos del Excel '
               || '(ajuste no documentado de $ 0,26 en la fila 107 y $ 0,01 de importes con centavos); por eso algunos cierres muestran −$ 0,27 donde el Excel muestra $ 0.'
 WHERE hoja = 'JARDIN' AND segmento = 'JARDIN';
