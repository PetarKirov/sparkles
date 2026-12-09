// Resolves pretext's `./x.js` imports to its `./x.ts` sources, so Node's
// type stripping runs the library straight from a checkout.
import { registerHooks } from 'node:module';

registerHooks({
  resolve(specifier, context, next) {
    if (specifier.startsWith('.') && specifier.endsWith('.js')) {
      try {
        return next(specifier.slice(0, -3) + '.ts', context);
      } catch {}
    }
    return next(specifier, context);
  },
});
